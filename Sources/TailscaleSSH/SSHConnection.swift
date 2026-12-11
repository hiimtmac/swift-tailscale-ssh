// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Logging
import NIOCore
import NIOSSH

/// Event-loop lifecycle and admission state for one connection. The TCP scope
/// owns `run`; queued publications never own or escape the underlying stream.
final class SSHConnection: ChannelInboundHandler, Sendable {
	typealias InboundIn = ByteBuffer

	enum Publication: Sendable {
		case session(Session)
		case forward(Forward)
	}

	struct Session: Sendable {
		let connection: NIOAsyncChannel<SSHSessionEvent, SSHChannelData>
		let events: SessionEventHandler
	}

	/// A `direct-tcpip` channel waiting for its target. NIOSSH confirms the
	/// open when `opened` succeeds and refuses it when `opened` fails; every
	/// path completes it exactly once.
	struct Forward: Sendable {
		let channel: any Channel
		let request: SSHChannelType.DirectTCPIP
		let opened: EventLoopPromise<Void>
	}

	struct State {
		var channels = 0
		var stopped = false
		var failure: any Error?
	}

	let channel: any Channel
	let authentication: AuthenticationBridge
	let limits: SSHLimits
	/// Whether the handler serves `direct-tcpip` (``SSHLocalForwardingHandler``).
	let forwards: Bool
	let logger: Logger
	let sessions: AsyncStream<Publication>
	let signal: AsyncStream<Publication>.Continuation
	let state: NIOLoopBoundBox<State>

	init(
		channel: any Channel,
		methods: NIOSSHAvailableUserAuthenticationMethods,
		limits: SSHLimits,
		logger: Logger,
		forwards: Bool = false
	) {
		self.channel = channel
		self.limits = limits
		self.forwards = forwards
		self.logger = logger
		self.authentication = AuthenticationBridge(
			channel: channel,
			methods: methods,
			limit: limits.pendingAuthentication
		)
		self.state = .makeBoxSendingValue(State(), eventLoop: channel.eventLoop)
		(sessions, signal) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(limits.channelsPerConnection))
	}

	func accept(
		channel: any Channel,
		type: SSHChannelType
	) -> EventLoopFuture<Void> {
		// NIOSSH exposes the peer's advertised size before this initializer runs.
		// Reject zero before publishing a session: otherwise its outbound writer
		// can repeatedly split pending data into zero-byte packets without progress.
		channel.eventLoop.preconditionInEventLoop()
		do {
			guard let options = channel.syncOptions else { throw ChannelError.operationUnsupported }
			guard try options.getOption(SSHChildChannelOptions.peerMaximumMessageLength) > 0 else {
				throw SSHError.invalidPacketSize
			}
			if case .directTCPIP(let request) = type, forwards {
				return prepareForward(channel: channel, request: request)
			}
			return prepareSession(channel: channel, type: type)
		} catch {
			return channel.eventLoop.makeFailedFuture(error)
		}
	}

	/// Installs session flow control after the provider's admission checks.
	/// Synthetic-channel tests use this boundary to exercise read demand.
	func prepareSession(
		channel: any Channel,
		type: SSHChannelType
	) -> EventLoopFuture<Void> {
		channel.eventLoop.makeCompletedFuture {
			guard !self.state.value.stopped else { throw SSHError.closed }
			guard type == .session else { throw SSHError.unsupportedChannel }
			guard self.state.value.channels < self.limits.channelsPerConnection else { throw SSHError.channelLimit }
			guard let options = channel.syncOptions else { throw ChannelError.operationUnsupported }
			try options.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
			let events = SessionEventHandler(channel: channel, limits: self.limits)
			try channel.pipeline.syncOperations.addHandler(events)
			let asyncChannel = try NIOAsyncChannel<SSHSessionEvent, SSHChannelData>(
				wrappingChannelSynchronously: channel,
				configuration: .init(
					// NIO resumes reads strictly below the low watermark. Zero
					// would permanently stop input after the first full queue.
					backPressureStrategy: .init(lowWatermark: 1, highWatermark: min(8, self.limits.pendingEvents)),
					isOutboundHalfClosureEnabled: false
				)
			)
			self.state.value.channels += 1
			guard case .enqueued = self.signal.yield(.session(Session(connection: asyncChannel, events: events))) else {
				self.state.value.channels -= 1
				throw SSHError.closed
			}
		}
	}

	/// Admits a forwarding channel; it opens once the handler connects its target.
	private func prepareForward(
		channel: any Channel,
		request: SSHChannelType.DirectTCPIP
	) -> EventLoopFuture<Void> {
		guard !state.value.stopped else { return channel.eventLoop.makeFailedFuture(SSHError.closed) }
		guard state.value.channels < limits.channelsPerConnection else {
			return channel.eventLoop.makeFailedFuture(SSHError.channelLimit)
		}
		let opened = channel.eventLoop.makePromise(of: Void.self)
		state.value.channels += 1
		guard case .enqueued = signal.yield(.forward(Forward(channel: channel, request: request, opened: opened)))
		else {
			state.value.channels -= 1
			opened.fail(SSHError.closed)
			return opened.futureResult
		}
		return opened.futureResult
	}

	func run<Handler: SSHConnectionHandler>(_ handler: Handler) async throws(SSHError) {
		await withTaskGroup(of: Void.self) { work in
			work.addTask {
				for await request in self.authentication.requests {
					if Task.isCancelled { break }
					do {
						let outcome = try await handler.authenticate(request.value)
						try await self.channel.eventLoop.submit {
							self.authentication.complete(id: request.id, outcome: outcome)
						}.get()
					} catch {
						self.logger.debug("SSH authentication ended", metadata: ["error": "\(error)"])
						do {
							try await self.channel.eventLoop.submit {
								self.state.value.failure = error
								self.channel.close(promise: nil)
							}.get()
						} catch {
							self.logger.info("SSH authentication cleanup failed", metadata: ["error": "\(error)"])
							self.channel.close(promise: nil)
						}
						break
					}
				}
			}
			work.addTask { await self.runSessions(handler) }
			do {
				try await self.channel.closeFuture.get()
			} catch {
				self.logger.info("SSH connection close failed", metadata: ["error": "\(error)"])
			}
			work.cancelAll()
		}
		do {
			let failure = try await channel.eventLoop.submit { self.state.value.failure }.get()
			if let failure { throw SSHError.wrapping(failure) }
			if Task.isCancelled { throw SSHError.cancelled }
		} catch {
			throw .wrapping(error)
		}
	}

	private func runSessions<Handler: SSHConnectionHandler>(_ handler: Handler) async {
		await withTaskGroup(of: Void.self) { work in
			var pending = 0
			for await publication in sessions {
				if Task.isCancelled {
					Self.refuse(publication)
					break
				}
				work.addTask {
					switch publication {
					case .session(let session): await self.handle(session, using: handler)
					case .forward(let forward): await self.forward(forward, using: handler)
					}
					do {
						try await self.channel.eventLoop.submit { self.state.value.channels -= 1 }.get()
					} catch {
						self.logger.info("SSH channel release failed", metadata: ["error": "\(error)"])
					}
				}
				pending += 1
				if pending == limits.channelsPerConnection {
					await work.next()
					pending -= 1
				}
			}
			work.cancelAll()
		}
		// `stop()` finished the stream; refuse forwards it still holds.
		for await publication in sessions { Self.refuse(publication) }
	}

	private static func refuse(_ publication: Publication) {
		if case .forward(let forward) = publication { forward.opened.fail(SSHError.closed) }
	}

	/// Connects the target, opens the channel, then copies both directions
	/// with half-closure, as gliderssh's `bicopy` does.
	private func forward<Handler: SSHConnectionHandler>(_ forward: Forward, using handler: Handler) async {
		let channel = forward.channel
		guard let forwarding = handler as? any SSHLocalForwardingHandler else {
			forward.opened.fail(SSHError.unsupportedChannel)
			return
		}
		let target: NIOAsyncChannel<ByteBuffer, ByteBuffer>
		do {
			target = try await forwarding.connect(forward.request)
		} catch {
			logger.debug("SSH forwarding target refused", metadata: ["error": "\(error)"])
			forward.opened.fail(error)
			return
		}
		let local: NIOAsyncChannel<ByteBuffer, ByteBuffer>
		do {
			local = try await channel.eventLoop.submit {
				guard !self.state.value.stopped else { throw SSHError.closed }
				guard let options = channel.syncOptions else { throw ChannelError.operationUnsupported }
				try options.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
				try channel.pipeline.syncOperations.addHandler(ForwardedBytesHandler())
				return try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
					wrappingChannelSynchronously: channel,
					configuration: .init(
						backPressureStrategy: .init(lowWatermark: 1, highWatermark: min(8, self.limits.pendingEvents)),
						isOutboundHalfClosureEnabled: true
					)
				)
			}.get()
		} catch {
			forward.opened.fail(error)
			target.channel.close(promise: nil)
			return
		}
		forward.opened.succeed()
		// Closing the SSH channel or connection ends the target too. The
		// reverse waits for the copies: the target closes as soon as both of
		// its directions end, while its inbound stream may still hold bytes
		// for the client, and closing the SSH channel then would drop them.
		channel.closeFuture.whenComplete { _ in target.channel.close(promise: nil) }
		do {
			try await withTaskCancellationHandler {
				try await local.executeThenClose { localInput, localOutput in
					try await target.executeThenClose { targetInput, targetOutput in
						await withTaskGroup(of: Void.self) { copies in
							copies.addTask { await Self.copy(localInput, to: targetOutput) }
							copies.addTask { await Self.copy(targetInput, to: localOutput) }
						}
					}
					// As for sessions: NIOSSH fails a child's closeFuture on
					// transport errors, so observe it inside the throwing body.
					channel.close(promise: nil)
					try await channel.closeFuture.get()
				}
			} onCancel: {
				channel.close(promise: nil)
			}
		} catch {
			if !Task.isCancelled {
				logger.debug("SSH forwarding ended", metadata: ["error": "\(error)"])
			}
		}
		do {
			try await channel.closeFuture.get()
		} catch {
			logger.debug("SSH forwarding cleanup ended", metadata: ["error": "\(error)"])
		}
	}

	/// One direction: copy until end of input or a failure, then half-close the
	/// output so the other side can finish (gliderssh `halfCloseWrite`).
	private static func copy(
		_ input: NIOAsyncChannelInboundStream<ByteBuffer>,
		to output: NIOAsyncChannelOutboundWriter<ByteBuffer>
	) async {
		do {
			for try await bytes in input { try await output.write(bytes) }
		} catch {
			// The peer or the target failed; finishing below ends this direction.
		}
		output.finish()
	}

	private func handle<Handler: SSHConnectionHandler>(
		_ publication: Session,
		using handler: Handler
	) async {
		let channel = publication.connection.channel
		do {
			try await withTaskCancellationHandler {
				try await publication.connection.executeThenClose { inbound, _ in
					let events = SSHSessionEvents(input: inbound, handler: publication.events)
					do {
						// Release the stream as `handle` returns, while the event loop
						// runs and before the close below lets the peer observe the end,
						// even if the application keeps a copy of the session handle.
						defer { events.source.end() }
						try await handler.handle(
							SSHSession(events: events, channel: channel, handler: publication.events)
						)
					}
					// NIOSSH 0.15.1 fails child closeFuture on transport errors,
					// contrary to Channel's contract. Observe it in the throwing
					// body so NIOAsyncChannel propagates the error without its
					// successful-body cleanup assertion.
					channel.close(promise: nil)
					try await channel.closeFuture.get()
				}
			} onCancel: {
				channel.close(promise: nil)
			}
		} catch {
			if !Task.isCancelled {
				logger.debug("SSH session ended", metadata: ["error": "\(error)"])
			}
		}
		// Join removal even when application work failed or was cancelled.
		do {
			try await channel.closeFuture.get()
		} catch {
			logger.debug("SSH channel cleanup ended", metadata: ["error": "\(error)"])
		}
	}

	func channelInactive(context: ChannelHandlerContext) {
		stop()
		context.fireChannelInactive()
	}

	func errorCaught(
		context: ChannelHandlerContext,
		error: any Error
	) {
		state.value.failure = error
		stop()
		context.close(promise: nil)
	}

	func handlerRemoved(context: ChannelHandlerContext) {
		stop()
	}

	private func stop() {
		state.value.stopped = true
		authentication.stop()
		signal.finish()
	}
}
