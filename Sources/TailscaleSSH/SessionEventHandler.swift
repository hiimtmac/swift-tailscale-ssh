// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import DequeModule
import NIOCore
import NIOSSH

/// Converts NIOSSH's data and request callbacks into one ordered stream.
/// Mutable pipeline state stays on the channel's checked event loop.
final class SessionEventHandler: ChannelInboundHandler, Sendable {
	typealias InboundIn = SSHChannelData
	typealias InboundOut = SSHSessionEvent

	struct Reply {
		let id: UInt64
		let completion: EventLoopPromise<Void>
		var accepted: Bool?
	}

	struct State {
		var events = 0
		var bytes = 0
		var stopped = false
		var inputClosed = false
		var outputClosure: EventLoopFuture<Void>?
		var nextReply: UInt64 = 0
		var replies: Deque<Reply> = []
		/// Data read in the current burst, not yet emitted; already counted in `bytes`.
		var coalesced: ByteBuffer?
		var coalescedStderr = false
	}

	/// NIOSSH delivers every buffered packet in one burst ending in
	/// `channelReadComplete`. Merging small packets up to this size keeps a full
	/// 2 MiB window of tiny packets far below the event cap, while a 32 KiB
	/// packet still becomes its own event without a copy.
	static var coalescingLimit: Int { 32 * 1024 }

	let channel: any Channel
	let limits: SSHLimits
	let state: NIOLoopBoundBox<State>

	init(
		channel: any Channel,
		limits: SSHLimits
	) {
		self.channel = channel
		self.limits = limits
		self.state = .makeBoxSendingValue(State(), eventLoop: channel.eventLoop)
	}

	func consumed(_ event: SSHSessionEvent) {
		state.value.events -= 1
		state.value.bytes -= event.byteCount
	}

	func finishSending() -> EventLoopFuture<Void> {
		guard !state.value.stopped else { return channel.eventLoop.makeFailedFuture(SSHError.closed) }
		if let completion = state.value.outputClosure { return completion }
		let completion = channel.close(mode: .output)
		state.value.outputClosure = completion
		return completion
	}

	func channelRead(
		context: ChannelHandlerContext,
		data: NIOAny
	) {
		let data = unwrapInboundIn(data)
		guard case .byteBuffer(let bytes) = data.data else {
			fail(.unsupportedChannel, context: context)
			return
		}
		guard !state.value.stopped else { return }
		guard bytes.readableBytes <= limits.pendingBytes - state.value.bytes else {
			fail(.bufferLimit, context: context)
			return
		}
		state.value.bytes += bytes.readableBytes
		let stderr = data.type == .stdErr
		if var pending = state.value.coalesced, state.value.coalescedStderr == stderr,
			pending.readableBytes + bytes.readableBytes <= Self.coalescingLimit
		{
			state.value.coalesced = nil
			pending.writeImmutableBuffer(bytes)
			state.value.coalesced = pending
			return
		}
		flush(context: context)
		guard !state.value.stopped else { return }
		state.value.coalesced = bytes
		state.value.coalescedStderr = stderr
	}

	func channelReadComplete(context: ChannelHandlerContext) {
		flush(context: context)
		context.fireChannelReadComplete()
	}

	/// Emits the coalesced data, whose bytes were counted as they arrived.
	private func flush(context: ChannelHandlerContext) {
		guard let bytes = state.value.coalesced else { return }
		state.value.coalesced = nil
		guard !state.value.stopped else { return }
		guard state.value.events < limits.pendingEvents else {
			fail(.bufferLimit, context: context)
			return
		}
		state.value.events += 1
		context.fireChannelRead(wrapInboundOut(.data(bytes, stderr: state.value.coalescedStderr)))
	}

	func userInboundEventTriggered(
		context: ChannelHandlerContext,
		event: Any
	) {
		switch event {
		case let request as SSHChannelRequestEvent.PseudoTerminalRequest:
			requestEvent(.terminal(request), wantsReply: request.wantReply, context: context)
		case let request as SSHChannelRequestEvent.ShellRequest:
			requestEvent(.shell, wantsReply: request.wantReply, context: context)
		case let request as SSHChannelRequestEvent.ExecRequest:
			requestEvent(.execute(request.command), wantsReply: request.wantReply, context: context)
		case let request as SSHChannelRequestEvent.EnvironmentRequest:
			requestEvent(
				.environment(name: request.name, value: request.value),
				wantsReply: request.wantReply,
				context: context
			)
		case let request as SSHChannelRequestEvent.SubsystemRequest:
			requestEvent(.subsystem(request.subsystem), wantsReply: request.wantReply, context: context)
		case let request as SSHChannelRequestEvent.WindowChangeRequest:
			emit(.resize(request), context: context)
		case let request as SSHChannelRequestEvent.SignalRequest:
			emit(.signal(request.signal), context: context)
		case ChannelEvent.inputClosed:
			guard !state.value.inputClosed else { return }
			state.value.inputClosed = true
			// Keep the event stream open for a final Close and preserve output.
			emit(.eof, context: context)
		default:
			context.fireUserInboundEventTriggered(event)
		}
		context.fireChannelReadComplete()
	}

	private func requestEvent(
		_ kind: SSHRequest.Kind,
		wantsReply: Bool,
		context: ChannelHandlerContext
	) {
		guard !state.value.stopped else { return }
		guard state.value.replies.count < limits.pendingEvents else {
			fail(.bufferLimit, context: context)
			return
		}
		let id = state.value.nextReply
		state.value.nextReply &+= 1
		if wantsReply {
			state.value.replies.append(Reply(id: id, completion: channel.eventLoop.makePromise()))
		}
		let request = SSHRequest(kind: kind, wantsReply: wantsReply) { accepted throws(SSHError) in
			guard wantsReply else { return }
			do {
				try await self.channel.eventLoop.flatSubmit {
					self.respond(id: id, accepting: accepted)
				}.get()
			} catch {
				throw .wrapping(error)
			}
		}
		emit(.request(request), context: context)
	}

	func respond(
		id: UInt64,
		accepting: Bool
	) -> EventLoopFuture<Void> {
		guard !state.value.stopped else { return channel.eventLoop.makeFailedFuture(SSHError.closed) }
		guard let index = state.value.replies.firstIndex(where: { $0.id == id }),
			state.value.replies[index].accepted == nil
		else { return channel.eventLoop.makeFailedFuture(SSHError.alreadyReplied) }
		let completion = state.value.replies[index].completion
		state.value.replies[index].accepted = accepting
		while let first = state.value.replies.first, let accepted = first.accepted {
			state.value.replies.removeFirst()
			if accepted {
				channel.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: first.completion)
			} else {
				channel.triggerUserOutboundEvent(ChannelFailureEvent(), promise: first.completion)
			}
		}
		return completion.futureResult
	}

	private func emit(
		_ event: SSHSessionEvent,
		context: ChannelHandlerContext
	) {
		// Data read before this event stays ahead of it.
		flush(context: context)
		guard !state.value.stopped else { return }
		guard state.value.events < limits.pendingEvents,
			event.byteCount <= limits.pendingBytes - state.value.bytes
		else {
			fail(.bufferLimit, context: context)
			return
		}
		state.value.events += 1
		state.value.bytes += event.byteCount
		context.fireChannelRead(wrapInboundOut(event))
	}

	private func fail(
		_ error: SSHError,
		context: ChannelHandlerContext
	) {
		stop(error)
		context.fireErrorCaught(error)
		context.close(promise: nil)
	}

	private func stop(_ error: SSHError) {
		state.value.stopped = true
		while let reply = state.value.replies.popFirst() { reply.completion.fail(error) }
	}

	func channelInactive(context: ChannelHandlerContext) {
		flush(context: context)
		if !state.value.stopped {
			state.value.events += 1
			context.fireChannelRead(wrapInboundOut(.closed))
			context.fireChannelReadComplete()
		}
		stop(.closed)
		context.fireChannelInactive()
	}

	func handlerRemoved(context: ChannelHandlerContext) {
		stop(.closed)
	}
}
