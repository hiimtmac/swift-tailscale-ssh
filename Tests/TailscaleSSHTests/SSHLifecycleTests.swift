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

@Suite("SSH joined ownership", .timeLimit(.minutes(1)))
struct SSHLifecycleTests {
	@Test("Transport EOF releases the connection slot before the next client")
	func transportEOF() async throws(any Error) {
		try await SSHFixture.withServer(limits: .init(connections: 1), makeHandler: { _ in EchoHandler() }) {
			node,
			endpoint,
			loop,
			hostKey in
			for _ in 0..<3 {
				try await SSHTestClient.withConnection(node: node, endpoint: endpoint, loop: loop, hostKey: hostKey) {
					client in
					try await client.withSession { channel, input in
						try await channel.close(mode: .output).get()
						for try await _ in input {}
					}
				}
			}
		}
	}

	@Test("Cancellation joins pending authentication and active session handlers", arguments: [false, true])
	func cancellation(duringAuthentication: Bool) async throws(any Error) {
		let loops = MultiThreadedEventLoopGroup(numberOfThreads: 1)
		do {
			try await BridgeNodeFixture.withNode { node in
				let key = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
				let endpoint = try await SocketEndpoint(address: node.ipv4Address(), port: 8023)
				let server = SSHServer(at: endpoint, hostKeys: [key])
				let (ready, readiness) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
				let (entered, entry) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
				let (stopped, stop) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
				defer {
					readiness.finish()
					entry.finish()
					stop.finish()
				}
				try await withThrowingTaskGroup(of: Void.self) { work in
					defer { work.cancelAll() }
					work.addTask {
						try await server.run(node: node, on: loops, onListening: { _ in readiness.yield(()) }) {
							_ in
							WaitingHandler(
								duringAuthentication: duringAuthentication,
								entered: entry,
								stopped: stop
							)
						}
					}
					var readyIterator = ready.makeAsyncIterator()
					_ = try #require(await readyIterator.next())
					work.addTask {
						do {
							try await SSHTestClient.withConnection(
								node: node,
								endpoint: endpoint,
								loop: loops.next(),
								hostKey: key.publicKey
							) { client in
								try await client.withSession { _, input in
									for try await _ in input {}
								}
							}
						} catch {
							if !Task.isCancelled { throw error }
						}
					}
					var entryIterator = entered.makeAsyncIterator()
					_ = try #require(await entryIterator.next())
					work.cancelAll()
					try await work.waitForAll()
				}
				var stoppedIterator = stopped.makeAsyncIterator()
				_ = try #require(await stoppedIterator.next())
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

private struct WaitingHandler: SSHConnectionHandler {
	let duringAuthentication: Bool
	let entered: AsyncStream<Void>.Continuation
	let stopped: AsyncStream<Void>.Continuation
	var authenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .password }

	func authenticate(
		_ request: NIOSSHUserAuthenticationRequest
	) async throws(any Error) -> NIOSSHUserAuthenticationOutcome {
		if duringAuthentication {
			let (waiting, lifetime) = AsyncStream<Void>.makeStream()
			defer {
				lifetime.finish()
				stopped.yield(())
			}
			entered.yield(())
			for await _ in waiting {}
			try Task.checkCancellation()
		}
		return .success
	}

	func handle(_ session: SSHSession) async throws(any Error) {
		defer { stopped.yield(()) }
		entered.yield(())
		for try await _ in session.events {}
	}
}
