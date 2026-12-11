// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Logging
import NIOCore
import NIOEmbedded
@testable import NIOSSH
@testable import TailscaleSSH
import Testing

// Ported behavior: russh 0.65.0's channel_open_with_zero_max_packet_size_is_rejected.
// Exercise the real provider child channel; no encrypted provider source is patched.
struct SSHAdmissionTests {
	@Test("Session admission rejects a zero peer packet size", arguments: [UInt32(0), 1, 32_768])
	func peerPacketSize(_ size: UInt32) throws(any Error) {
		let parent = EmbeddedChannel()
		try parent.connect(to: .init(ipAddress: "127.0.0.1", port: 22)).wait()
		let owner = SSHConnection(channel: parent, methods: [], limits: .init(), logger: Logger(label: "test"))
		try parent.pipeline.syncOperations.addHandler(owner)
		let peer = AdmissionPeer(parent: parent)
		let multiplexer = SSHChannelMultiplexer(
			delegate: peer,
			allocator: parent.allocator,
			childChannelInitializer: { child, type in owner.accept(channel: child, type: type) },
			maximumPacketSize: 32_768
		)
		defer {
			multiplexer.parentChannelInactive()
			multiplexer.parentHandlerRemoved()
			parent.embeddedEventLoop.run()
			_ = try? parent.finish(acceptAlreadyClosed: true)
		}
		try multiplexer.receiveMessage(
			.channelOpen(
				.init(
					type: .session,
					senderChannel: 42,
					initialWindowSize: 65_536,
					maximumPacketSize: size
				)
			)
		)
		parent.embeddedEventLoop.run()
		let reply = try #require(try parent.readOutbound(as: SSHMessage.self))
		if size == 0 {
			guard case .channelOpenFailure(let failure) = reply else {
				Issue.record("Invalid peer packet size reached application admission")
				return
			}
			#expect(failure.recipientChannel == 42)
			#expect(owner.state.value.channels == 0)
		} else {
			guard case .channelOpenConfirmation(let confirmation) = reply else {
				Issue.record("A nonzero peer packet size must remain supported")
				return
			}
			#expect(confirmation.recipientChannel == 42)
			#expect(owner.state.value.channels == 1)
		}
	}
}

private final class AdmissionPeer: SSHMultiplexerDelegate {
	let parent: EmbeddedChannel
	init(parent: EmbeddedChannel) { self.parent = parent }
	var channel: any Channel? { parent }
	func writeFromChildChannel(_ message: SSHMessage, _ promise: EventLoopPromise<Void>?) {
		parent.write(message, promise: promise)
	}
	func flushFromChildChannel() { parent.flush() }
}
