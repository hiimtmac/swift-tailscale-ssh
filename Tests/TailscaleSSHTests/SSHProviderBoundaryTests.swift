// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import NIOCore
@testable import NIOSSH
import Testing

/// Project controls for the russh 0.65 hostile-input review, using our exact provider.
struct SSHProviderBoundaryTests {
	@Test("Identification lines retain the 255-byte limit", arguments: [255, 256])
	func identificationLength(_ length: Int) throws(any Error) {
		var parser = SSHPacketParser(isServer: true, allocator: .init())
		var bytes = ByteBuffer(string: "SSH-2.0-" + String(repeating: "x", count: length - 10) + "\r\n")
		parser.append(bytes: &bytes)
		if length == 255 {
			let packet = try parser.nextPacket()
			guard case .version(let version) = try #require(packet) else {
				Issue.record("Expected a version message")
				return
			}
			#expect(version.utf8.count == 253)
		} else {
			#expect(throws: (any Error).self) { try parser.nextPacket() }
		}
	}

	@Test("Known channel-open messages reject trailing payload", arguments: [false, true])
	func channelOpenTrailingBytes(_ trailing: Bool) throws(any Error) {
		var parser = SSHPacketParser(isServer: true, allocator: .init())
		var version = ByteBuffer(string: "SSH-2.0-project-control\r\n")
		parser.append(bytes: &version)
		let versionPacket = try parser.nextPacket()
		_ = try #require(versionPacket)
		var payload = ByteBuffer()
		payload.writeSSHMessage(
			.channelOpen(
				.init(
					type: .session,
					senderChannel: 7,
					initialWindowSize: 65_536,
					maximumPacketSize: 32_768
				)
			)
		)
		if trailing { payload.writeInteger(UInt8(1)) }
		// RFC 4253 packet framing: length, padding length, payload, at least four padding bytes.
		let padding = 8 - ((5 + payload.readableBytes) % 8) + 8
		var frame = ByteBuffer()
		frame.writeInteger(UInt32(1 + payload.readableBytes + padding))
		frame.writeInteger(UInt8(padding))
		frame.writeBuffer(&payload)
		frame.writeRepeatingByte(0, count: padding)
		parser.append(bytes: &frame)
		if trailing {
			#expect(throws: (any Error).self) { try parser.nextPacket() }
		} else {
			let packet = try parser.nextPacket()
			guard case .channelOpen(let message) = try #require(packet) else {
				Issue.record("Expected channel-open control")
				return
			}
			#expect(message.senderChannel == 7)
		}
	}

	@Test("Terminal mode operands reject truncation", arguments: [0, 1, 2, 3, 4])
	func terminalModeOperand(_ count: Int) throws(any Error) {
		var bytes = ByteBuffer()
		bytes.writeInteger(UInt8(1))
		bytes.writeRepeatingByte(0, count: count)
		if count == 4 {
			bytes.writeInteger(UInt8(0))
			let modes = try bytes.readSSHTerminalModes()
			#expect(modes.modeMapping[.init(rawValue: 1)]?.rawValue == 0)
		} else {
			#expect(throws: (any Error).self) { try bytes.readSSHTerminalModes() }
		}
	}
}
