// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Logging
import NIOCore
import NIOEmbedded
import NIOSSH
@testable import TailscaleSSH
import Testing

@Suite("SSH read demand")
struct SSHBackpressureTests {
	@Test("Default capacity accepts a buffered provider window in one read callback")
	func bufferedWindow() async throws(any Error) {
		let channel = NIOAsyncTestingChannel()
		let owner = SSHConnection(channel: channel, methods: [], limits: .init(), logger: Logger(label: "test"))
		try await channel.eventLoop.flatSubmit { owner.prepareSession(channel: channel, type: .session) }.get()
		var sessions = owner.sessions.makeAsyncIterator()
		guard case .session(let publication) = try #require(await sessions.next()) else {
			Issue.record("expected a session")
			return
		}
		try await publication.connection.executeThenClose { input, _ in
			var events = SSHSessionEvents(input: input, handler: publication.events).makeAsyncIterator()
			// NIOSSH drains its entire buffered receive window before readComplete.
			// Its 32 KiB maximum packet setting advertises a 64-packet (2 MiB)
			// byte window. Here the peer uses ordinary 16 KiB data packets.
			try await channel.testingEventLoop.executeInContext {
				for _ in 0..<128 {
					channel.pipeline.syncOperations.fireChannelRead(
						NIOAny(
							SSHChannelData(
								type: .channel,
								data: .byteBuffer(ByteBuffer(repeating: 73, count: 16_384))
							)
						)
					)
				}
				channel.pipeline.fireChannelReadComplete()
			}
			// Packets below 32 KiB are coalesced within the burst, so
			// the 2 MiB arrive as 64 events of two packets each.
			var received = 0
			var count = 0
			while received < 128 * 16_384 {
				let event = try #require(try await events.next())
				guard case .data(let bytes, false) = event else {
					Issue.record("Expected every buffered data packet before channel closure")
					return
				}
				#expect(bytes.readableBytes == 32_768)
				#expect(bytes == ByteBuffer(repeating: 73, count: bytes.readableBytes))
				received += bytes.readableBytes
				count += 1
			}
			#expect(count == 64)
		}
		_ = try await channel.finish(acceptAlreadyClosed: true)
	}

	@Test("Draining a full session queue resumes transport reads")
	func resumesReads() async throws(any Error) {
		let channel = NIOAsyncTestingChannel()
		let reads = SSHReadCounter(channel: channel)
		let owner = SSHConnection(channel: channel, methods: [], limits: .init(), logger: Logger(label: "test"))
		try await channel.testingEventLoop.executeInContext {
			try channel.pipeline.syncOperations.addHandler(reads)
		}
		try await channel.eventLoop.flatSubmit { owner.prepareSession(channel: channel, type: .session) }.get()
		var sessions = owner.sessions.makeAsyncIterator()
		guard case .session(let publication) = try #require(await sessions.next()) else {
			Issue.record("expected a session")
			return
		}
		try await publication.connection.executeThenClose { input, _ in
			var events = SSHSessionEvents(input: input, handler: publication.events).makeAsyncIterator()
			for _ in 0..<8 {
				try await channel.writeInbound(
					SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(string: "packet")))
				)
			}
			let before = try await channel.testingEventLoop.executeInContext { reads.count.value }
			channel.read()
			let paused = try await channel.testingEventLoop.executeInContext { reads.count.value }
			#expect(paused == before)
			for _ in 0..<8 { _ = try #require(try await events.next()) }
			let resumed = try await channel.testingEventLoop.executeInContext { reads.count.value }
			#expect(resumed > paused)
		}
		_ = try await channel.finish(acceptAlreadyClosed: true)
	}
}

private final class SSHReadCounter: ChannelOutboundHandler, Sendable {
	typealias OutboundIn = SSHChannelData
	let count: NIOLoopBoundBox<Int>

	init(channel: any Channel) {
		count = .makeBoxSendingValue(0, eventLoop: channel.eventLoop)
	}

	func read(context: ChannelHandlerContext) {
		count.value += 1
		context.read()
	}
}
