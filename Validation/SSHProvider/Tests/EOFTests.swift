// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

#if SSH
	@testable import NIOSSH
	import Testing

	// Project-authored focused provider reproducer. No original upstream suite is run.
	@Suite("NIOSSH EOF transitions")
	struct EOFTests {
		@Test("Receiving EOF still permits the first local EOF")
		func remoteFirst() throws(any Error) {
			var state = Self.active()
			try state.receiveChannelEOF(.init(recipientChannel: 1))
			try state.sendChannelEOF(.init(recipientChannel: 2))
			#expect(state.sentEOF)
			#expect(throws: (any Error).self) { try state.sendChannelEOF(.init(recipientChannel: 2)) }
		}

		@Test("Sending EOF twice is rejected before receiving peer EOF")
		func duplicate() throws(any Error) {
			var state = Self.active()
			try state.sendChannelEOF(.init(recipientChannel: 2))
			#expect(throws: (any Error).self) { try state.sendChannelEOF(.init(recipientChannel: 2)) }
			try state.receiveChannelEOF(.init(recipientChannel: 1))
		}

		private static func active() -> ChildChannelStateMachine {
			var state = ChildChannelStateMachine(localChannelID: 1)
			state.receiveChannelOpen(
				.init(type: .session, senderChannel: 2, initialWindowSize: 65_536, maximumPacketSize: 32_768)
			)
			state.sendChannelOpenConfirmation(
				.init(recipientChannel: 2, senderChannel: 1, initialWindowSize: 65_536, maximumPacketSize: 32_768)
			)
			return state
		}
	}
#endif
