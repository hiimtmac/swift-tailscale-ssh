// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import NIOCore
import NIOPosix
import NIOSSH
@_spi(TestSupport) import Tailscale
@_spi(AdapterSupport) import TailscaleSSH
import Testing

@Suite("SSH local forwarding channels", .timeLimit(.minutes(1)))
struct SSHLocalForwardingTests {
	/// The handler chooses the destination; the requested target is informational here.
	static var target: SSHChannelType {
		get throws {
			try .directTCPIP(
				.init(
					targetHost: "127.0.0.1",
					targetPort: 7,
					originatorAddress: SocketAddress(ipAddress: "127.0.0.1", port: 1)
				)
			)
		}
	}

	@Test("A handler without forwarding refuses direct-tcpip, and the connection keeps serving sessions")
	func refusedByDefault() async throws(any Error) {
		try await SSHFixture.withServer(makeHandler: { _ in EchoHandler() }) { node, endpoint, loop, hostKey in
			try await SSHTestClient.withConnection(node: node, endpoint: endpoint, loop: loop, hostKey: hostKey) {
				client in
				try await Self.expectRefused(client)
				try await Self.expectEcho(client, type: .session)
			}
		}
	}

	@Test("A forwarding handler's target receives the channel's bytes and EOF, and its reply and EOF return")
	func forwardsBothWays() async throws(any Error) {
		try await withEchoTarget { port in
			try await SSHFixture.withServer(makeHandler: { _ in ForwardingHandler(port: port) }) {
				node,
				endpoint,
				loop,
				hostKey in
				try await SSHTestClient.withConnection(node: node, endpoint: endpoint, loop: loop, hostKey: hostKey) {
					client in
					try await Self.expectEcho(client, type: Self.target)
					try await Self.expectEcho(client, type: Self.target)
				}
			}
		}
	}

	@Test("A handler that throws refuses the channel, and the connection keeps serving sessions")
	func connectFailure() async throws(any Error) {
		try await SSHFixture.withServer(makeHandler: { _ in ForwardingHandler(port: nil) }) {
			node,
			endpoint,
			loop,
			hostKey in
			try await SSHTestClient.withConnection(node: node, endpoint: endpoint, loop: loop, hostKey: hostKey) {
				client in
				try await Self.expectRefused(client)
				try await Self.expectEcho(client, type: .session)
			}
		}
	}

	private static func expectRefused(_ client: SSHTestClient) async throws(any Error) {
		let refusal = await #expect(throws: NIOSSHError.self) {
			try await client.withSession(type: Self.target) { _, _ in Issue.record("forwarding opened") }
		}
		#expect(refusal?.type == .channelSetupRejected)
	}

	/// Sends 8 KiB, half-closes, and expects the same bytes back before EOF.
	private static func expectEcho(_ client: SSHTestClient, type: SSHChannelType) async throws(any Error) {
		try await client.withSession(type: type) { channel, inbound in
			let expected = ByteBuffer(repeating: 0x5a, count: 8192)
			try await channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(expected))).get()
			try await channel.close(mode: .output).get()
			var result = ByteBuffer()
			for try await value in inbound {
				guard case .byteBuffer(var bytes) = value.data else { throw TestFailure.application }
				result.writeBuffer(&bytes)
			}
			#expect(result == expected)
		}
	}
}

/// Accepts every connection and forwards it to a loopback port, or refuses
/// every channel when `port` is nil.
struct ForwardingHandler: SSHLocalForwardingHandler {
	let port: Int?
	let echo = EchoHandler()

	var authenticationMethods: NIOSSHAvailableUserAuthenticationMethods { echo.authenticationMethods }

	func authenticate(
		_ request: NIOSSHUserAuthenticationRequest
	) async throws(any Error) -> NIOSSHUserAuthenticationOutcome {
		try await echo.authenticate(request)
	}

	func handle(_ session: SSHSession) async throws(any Error) { try await echo.handle(session) }

	func connect(
		_ request: SSHChannelType.DirectTCPIP
	) async throws(any Error) -> NIOAsyncChannel<ByteBuffer, ByteBuffer> {
		guard let port else { throw TestFailure.application }
		return try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
			.channelOption(.allowRemoteHalfClosure, value: true)
			.connect(host: "127.0.0.1", port: port) { channel in
				channel.eventLoop.makeCompletedFuture {
					try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
						wrappingChannelSynchronously: channel,
						configuration: .init(isOutboundHalfClosureEnabled: true)
					)
				}
			}
	}
}

/// A loopback TCP server echoing each connection's bytes and its EOF.
private func withEchoTarget(_ body: @Sendable (Int) async throws(any Error) -> Void) async throws(any Error) {
	let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
		.childChannelOption(.allowRemoteHalfClosure, value: true)
		.bind(host: "127.0.0.1", port: 0) { channel in
			channel.eventLoop.makeCompletedFuture {
				try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
					wrappingChannelSynchronously: channel,
					configuration: .init(isOutboundHalfClosureEnabled: true)
				)
			}
		}
	let port = try #require(listener.channel.localAddress?.port)
	try await listener.executeThenClose { connections in
		try await withThrowingTaskGroup(of: Void.self) { group in
			group.addTask {
				try await withThrowingDiscardingTaskGroup { accepted in
					for try await connection in connections {
						accepted.addTask {
							try await connection.executeThenClose { input, output in
								for try await bytes in input { try await output.write(bytes) }
								output.finish()
							}
						}
					}
				}
			}
			try await body(port)
			group.cancelAll()
		}
	}
}
