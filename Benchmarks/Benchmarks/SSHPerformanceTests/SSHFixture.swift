// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Crypto
import NIOCore
import NIOPosix
import NIOSSH
@_spi(TestSupport) import Tailscale
import TailscaleSSH
@_spi(TestSupport) import TailscaleTestSupport
import Testing

enum SSHFixture {
	static func withServer<Handler: SSHConnectionHandler>(
		limits: SSHLimits = .init(),
		makeHandler: @escaping @Sendable (SSHConnectionContext) async throws(any Error) -> Handler,
		body:
			@Sendable (TailscaleNode, SocketEndpoint, any EventLoop, NIOSSHPublicKey) async throws(any Error) ->
			Void
	) async throws(any Error) {
		let loops = MultiThreadedEventLoopGroup(numberOfThreads: 1)
		do {
			try await BridgeNodeFixture.withNode { node in
				let endpoint = try await SocketEndpoint(address: node.ipv4Address(), port: 8022)
				let key = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
				let server = SSHServer(at: endpoint, hostKeys: [key], limits: limits)
				let (ready, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
				defer { signal.finish() }
				try await withThrowingTaskGroup(of: Void.self) { work in
					defer { work.cancelAll() }
					work.addTask {
						try await server.run(
							node: node,
							on: loops,
							onListening: { _ in signal.yield(()) },
							makeHandler: makeHandler
						)
					}
					var readiness = ready.makeAsyncIterator()
					_ = try #require(await readiness.next())
					try await body(node, endpoint, loops.next(), key.publicKey)
					work.cancelAll()
					try await work.waitForAll()
				}
				try await node.withTCPListener(at: endpoint) { _ in }
				#expect(try await loops.next().submit { 42 }.get() == 42)
			}
		} catch {
			do {
				try await loops.shutdownGracefully()
			} catch {
				Issue.record(error)
			}
			throw error
		}
		try await loops.shutdownGracefully()
	}
}

struct EchoHandler: SSHConnectionHandler {
	var authenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .password }

	func authenticate(
		_ request: NIOSSHUserAuthenticationRequest
	) async throws(any Error) -> NIOSSHUserAuthenticationOutcome {
		if case .password(let password) = request.request, password.password == "secret" { return .success }
		return .failure
	}

	func handle(_ session: SSHSession) async throws(any Error) {
		for try await event in session.events {
			switch event {
			case .data(let bytes, let stderr): try await session.write(bytes, stderr: stderr)
			case .request(let request): try await request.reply(accepting: true)
			case .eof:
				try await session.sendExitStatus(0)
				return
			case .closed: return
			case .resize, .signal: break
			}
		}
	}
}
