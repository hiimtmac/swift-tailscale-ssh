// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Crypto
import NIOCore
import NIOSSH
import Synchronization
@_spi(TestSupport) import Tailscale
import TailscaleSSH
import Testing

@Suite("SSH over real userspace TCP", .timeLimit(.minutes(1)))
struct SSHIntegrationTests {
	@Test("Caller authentication and multiplexed channels preserve bytes through EOF")
	func multiplexing() async throws(any Error) {
		let connections = Mutex(0)
		try await SSHFixture.withServer(makeHandler: { context in
			#expect(context.localEndpoint.port == 8022)
			connections.withLock { $0 += 1 }
			return EchoHandler()
		}) { node, endpoint, loop, hostKey in
			try await SSHTestClient.withConnection(node: node, endpoint: endpoint, loop: loop, hostKey: hostKey) {
				client in
				try await withThrowingTaskGroup(of: Void.self) { work in
					for index in 0..<4 {
						work.addTask {
							try await client.withSession { channel, inbound in
								let expected = ByteBuffer(repeating: UInt8(index), count: 4096)
								try await channel.writeAndFlush(
									SSHChannelData(type: .channel, data: .byteBuffer(expected))
								).get()
								try await channel.close(mode: .output).get()
								var result = ByteBuffer()
								for try await value in inbound {
									guard case .byteBuffer(var bytes) = value.data else {
										throw TestFailure.application
									}
									result.writeBuffer(&bytes)
								}
								#expect(result == expected)
							}
						}
					}
					try await work.waitForAll()
				}
			}
			#expect(connections.withLock { $0 } == 1)
		}
	}

	@Test("Wrong credentials and host keys fail without stopping the listener", arguments: [false, true])
	func rejection(wrongHost: Bool) async throws(any Error) {
		try await SSHFixture.withServer(makeHandler: { _ in EchoHandler() }) { node, endpoint, loop, key in
			let expected = wrongHost ? NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey : key
			await #expect(throws: (any Error).self) {
				try await SSHTestClient.withConnection(
					node: node,
					endpoint: endpoint,
					loop: loop,
					hostKey: expected,
					password: wrongHost ? "secret" : "incorrect"
				) { client in
					try await client.withSession { _, _ in Issue.record("Rejected client opened a channel") }
				}
			}
			try await SSHTestClient.withConnection(node: node, endpoint: endpoint, loop: loop, hostKey: key) {
				client in
				try await client.withSession { channel, _ in try await channel.close().get() }
			}
		}
	}

	@Test("A slow channel does not prevent an independent channel from completing")
	func slowReader() async throws(any Error) {
		try await SSHFixture.withServer(makeHandler: { _ in EchoHandler() }) { node, endpoint, loop, key in
			try await SSHTestClient.withConnection(node: node, endpoint: endpoint, loop: loop, hostKey: key) {
				client in
				let (ready, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
				let (release, unblock) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
				defer {
					signal.finish()
					unblock.finish()
				}
				try await withThrowingTaskGroup(of: Void.self) { work in
					work.addTask {
						try await client.withSession { channel, input in
							async let upload: Void = Self.upload(channel: channel, count: 256, signal: signal)
							var wait = release.makeAsyncIterator()
							_ = try #require(await wait.next())
							var bytes = 0
							for try await value in input {
								guard case .byteBuffer(let buffer) = value.data else {
									throw TestFailure.application
								}
								#expect(buffer == ByteBuffer(repeating: 73, count: buffer.readableBytes))
								bytes += buffer.readableBytes
							}
							try await upload
							#expect(bytes == 4_194_304)
						}
					}
					var wait = ready.makeAsyncIterator()
					_ = try #require(await wait.next())
					try await client.withSession { channel, input in
						try await channel.writeAndFlush(
							SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(string: "independent")))
						).get()
						try await channel.close(mode: .output).get()
						var result = ByteBuffer()
						for try await value in input {
							guard case .byteBuffer(var data) = value.data else { throw TestFailure.application }
							result.writeBuffer(&data)
						}
						#expect(String(buffer: result) == "independent")
					}
					unblock.yield(())
					try await work.waitForAll()
				}
			}
		}
	}

	private static func upload(
		channel: any Channel,
		count: Int,
		signal: AsyncStream<Void>.Continuation
	) async throws(any Error) {
		for index in 0..<count {
			try await channel.writeAndFlush(
				SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(repeating: 73, count: 16_384)))
			).get()
			if index == 63 { signal.yield(()) }
		}
		try await channel.close(mode: .output).get()
	}
}
