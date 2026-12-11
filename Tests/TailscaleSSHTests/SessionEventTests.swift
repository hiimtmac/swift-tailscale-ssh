// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import NIOCore
import NIOEmbedded
import NIOSSH
@testable import TailscaleSSH
import Testing

// Project-authored behavior tests for tailscale-rs/src/ssh/channel_server.rs;
// the selected Rust source has no unit-test definitions.
@Suite("SSH session events")
struct SessionEventTests {
	@Test("PTY and resize preserve complete wire dimensions", arguments: [0, 80, 65_535, 65_536, Int(UInt32.max)])
	func dimensions(_ dimension: Int) throws(any Error) {
		let channel = EmbeddedChannel()
		let handler = SessionEventHandler(channel: channel, limits: .init())
		try channel.pipeline.syncOperations.addHandler(handler)
		channel.pipeline.fireUserInboundEventTriggered(
			SSHChannelRequestEvent.PseudoTerminalRequest(
				wantReply: false,
				term: "xterm",
				terminalCharacterWidth: dimension,
				terminalRowHeight: 24,
				terminalPixelWidth: 0,
				terminalPixelHeight: 0,
				terminalModes: .init([:])
			)
		)
		let event = try #require(try channel.readInbound(as: SSHSessionEvent.self))
		guard case .request(let request) = event, case .terminal(let terminal) = request.kind else {
			Issue.record("Expected terminal request")
			return
		}
		#expect(terminal.terminalCharacterWidth == dimension)
		channel.pipeline.fireUserInboundEventTriggered(
			SSHChannelRequestEvent.WindowChangeRequest(
				terminalCharacterWidth: dimension,
				terminalRowHeight: 42,
				terminalPixelWidth: 0,
				terminalPixelHeight: 0
			)
		)
		guard case .resize(let size) = try #require(try channel.readInbound(as: SSHSessionEvent.self)) else {
			Issue.record("Expected resize event")
			return
		}
		#expect(size.terminalCharacterWidth == dimension)
		#expect(size.terminalRowHeight == 42)
		_ = try channel.finish(acceptAlreadyClosed: true)
	}

	@Test("Data precedes EOF and full close remains a distinct event")
	func halfClose() throws(any Error) {
		let channel = EmbeddedChannel()
		let handler = SessionEventHandler(channel: channel, limits: .init())
		try channel.pipeline.syncOperations.addHandler(handler)
		try channel.writeInbound(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(string: "hello"))))
		channel.pipeline.fireUserInboundEventTriggered(ChannelEvent.inputClosed)
		guard case .data(let bytes, let isError) = try #require(try channel.readInbound(as: SSHSessionEvent.self))
		else {
			Issue.record("Expected data")
			return
		}
		#expect(String(buffer: bytes) == "hello")
		#expect(!isError)
		guard case .eof = try #require(try channel.readInbound(as: SSHSessionEvent.self)) else {
			Issue.record("Expected EOF")
			return
		}
		channel.pipeline.fireChannelInactive()
		guard case .closed = try #require(try channel.readInbound(as: SSHSessionEvent.self)) else {
			Issue.record("Expected full closure")
			return
		}
		_ = try channel.finish(acceptAlreadyClosed: true)
	}

	@Test("A burst of tiny data packets is coalesced instead of failing the event cap")
	func tinyDataBurst() throws(any Error) {
		let channel = EmbeddedChannel()
		let handler = SessionEventHandler(channel: channel, limits: .init(pendingEvents: 4))
		try channel.pipeline.syncOperations.addHandler(handler)
		// NIOSSH delivers all buffered packets, then one channelReadComplete.
		for index in 0..<400 {
			let bytes = ByteBuffer(bytes: [UInt8(truncatingIfNeeded: index)])
			channel.pipeline.fireChannelRead(SSHChannelData(type: .channel, data: .byteBuffer(bytes)))
		}
		channel.pipeline.fireUserInboundEventTriggered(ChannelEvent.inputClosed)
		try channel.throwIfErrorCaught()
		guard case .data(let bytes, let isError) = try #require(try channel.readInbound(as: SSHSessionEvent.self))
		else {
			Issue.record("Expected one coalesced data event")
			return
		}
		#expect(bytes.readableBytes == 400 && !isError)
		#expect(Array(bytes.readableBytesView) == (0..<400).map { UInt8(truncatingIfNeeded: $0) })
		guard case .eof = try #require(try channel.readInbound(as: SSHSessionEvent.self)) else {
			Issue.record("Expected EOF after the data")
			return
		}
		_ = try channel.finish(acceptAlreadyClosed: true)
	}

	@Test("Signal flood fails the channel instead of silently dropping events")
	func controlLimit() throws(any Error) {
		let channel = EmbeddedChannel()
		let handler = SessionEventHandler(channel: channel, limits: .init(pendingEvents: 4))
		try channel.pipeline.syncOperations.addHandler(handler)
		for _ in 0..<5 {
			channel.pipeline.fireUserInboundEventTriggered(SSHChannelRequestEvent.SignalRequest(signal: "INT"))
		}
		#expect(throws: SSHError.self) { try channel.throwIfErrorCaught() }
		_ = try channel.finish(acceptAlreadyClosed: true)
	}
}
