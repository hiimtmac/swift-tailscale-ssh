// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import NIOCore
import NIOEmbedded
import NIOSSH
@testable import TailscaleSSH
import Testing

@Suite("SSH request replies")
struct SSHRequestTests {
	@Test("Out-of-order decisions are emitted in request order and cannot be reused")
	func orderedReplies() async throws(any Error) {
		let channel = NIOAsyncTestingChannel()
		let events = SessionEventHandler(channel: channel, limits: .init())
		let replies = ReplyRecorder(channel: channel)
		try await channel.testingEventLoop.executeInContext {
			try channel.pipeline.syncOperations.addHandler(replies)
			try channel.pipeline.syncOperations.addHandler(events)
			for command in ["first", "second", "third"] {
				channel.pipeline.fireUserInboundEventTriggered(
					SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
				)
			}
			// These are decisions for actual requests injected above. Only the
			// wire-visible ordering is asserted; reply task scheduling is not.
			_ = events.respond(id: 2, accepting: true)
			_ = events.respond(id: 1, accepting: false)
			#expect(replies.values.value.isEmpty)
			_ = events.respond(id: 0, accepting: true)
			#expect(replies.values.value == [true, false, true])
		}
		for command in ["first", "second", "third"] {
			guard case .request(let request) = try #require(try await channel.readInbound(as: SSHSessionEvent.self))
			else {
				Issue.record("Expected request")
				return
			}
			guard case .execute(let value) = request.kind else {
				Issue.record("Expected exec")
				return
			}
			#expect(value == command)
			await #expect(throws: SSHError.self) { try await request.reply(accepting: true) }
		}
		_ = try await channel.finish()
	}

	@Test("Byte limit rejects oversized input before it enters the event queue")
	func byteLimit() throws(any Error) {
		let channel = EmbeddedChannel()
		let events = SessionEventHandler(channel: channel, limits: .init(pendingBytes: 4))
		try channel.pipeline.syncOperations.addHandler(events)
		#expect(throws: SSHError.self) {
			try channel.writeInbound(
				SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(string: "oversized")))
			)
		}
		#expect(try channel.readInbound(as: SSHSessionEvent.self) == nil)
		_ = try channel.finish(acceptAlreadyClosed: true)
	}
}

private final class ReplyRecorder: ChannelOutboundHandler, Sendable {
	typealias OutboundIn = SSHChannelData
	let values: NIOLoopBoundBox<[Bool]>

	init(channel: any Channel) {
		values = .makeBoxSendingValue([], eventLoop: channel.eventLoop)
	}

	func triggerUserOutboundEvent(
		context: ChannelHandlerContext,
		event: Any,
		promise: EventLoopPromise<Void>?
	) {
		if event is ChannelSuccessEvent {
			values.value.append(true)
		} else if event is ChannelFailureEvent {
			values.value.append(false)
		} else {
			Issue.record("Unexpected reply")
		}
		promise?.succeed(())
	}
}
