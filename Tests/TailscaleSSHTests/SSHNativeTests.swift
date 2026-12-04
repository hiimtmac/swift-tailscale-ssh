// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Crypto
import NIOCore
import NIOPosix
import NIOSSH
import NIOSSL
import PlatformFoundation
@testable @_spi(TestSupport) import Tailscale
import TailscaleSSH
import Testing

@Suite("OpenSSH over encrypted tailnet paths", .timeLimit(.minutes(3)))
struct SSHNativeTests {
	@Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFT_TAILSCALE_SSH_DIR"] != nil))
	func integration() async throws(any Error) {
		let env = ProcessInfo.processInfo.environment
		let directory = try #require(env["SWIFT_TAILSCALE_SSH_DIR"])
		let control = try #require(env["SWIFT_TAILSCALE_SSH_CONTROL"])
		let ca = try #require(env["SWIFT_TAILSCALE_SSH_CA"])
		let auth = try String(contentsOf: URL(filePath: #require(env["SWIFT_TAILSCALE_SSH_AUTH"])), encoding: .utf8)
		let node = try TailscaleNode(
			configuration: .init(controlURL: control, hostname: "swift-ssh", ephemeral: true),
			authKey: auth
		)
		let loops = MultiThreadedEventLoopGroup(numberOfThreads: 1)
		do {
			try await withThrowingTaskGroup(of: Void.self) { work in
				defer { work.cancelAll() }
				work.addTask {
					try await node.runNativeForTesting(clock: ContinuousClock(), trustRoots: .file(ca))
				}
				#expect(try await node.authorization() == .authorized)
				try await serve(node: node, loops: loops, directory: directory, clock: ContinuousClock())
				await node.shutdown()
				try await work.waitForAll()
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

	private func serve(
		node: TailscaleNode,
		loops: any EventLoopGroup,
		directory: String,
		clock: some Clock<Duration>
	) async throws(any Error) {
		let host = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
		let endpoint = try await SocketEndpoint(address: node.ipv4Address(), port: 8022)
		let server = SSHServer(at: endpoint, hostKeys: [host])
		let sessions = NativeSessionCount()
		let ready = NativeSSHReady(
			ip: endpoint.address.description,
			port: Int(endpoint.port),
			hostKey: String(openSSHPublicKey: host.publicKey)
		)
		let encoded = try JSONEncoder().encode(ready)
		try await withThrowingTaskGroup(of: Void.self) { work in
			defer { work.cancelAll() }
			work.addTask {
				try await server.run(
					node: node,
					on: loops,
					onListening: { _ in
						do {
							try encoded.write(to: URL(filePath: directory + "/swift-ready.json"), options: .atomic)
						} catch {
							Issue.record(error)
						}
					}
				) { context in
					#expect(context.peer?.hostname == "go-ssh")
					#expect(context.identity?.node.hostname == "go-ssh")
					#expect(context.identity?.user.loginName.isEmpty == false)
					return NativeSSHHandler(knownPeer: context.peer != nil, sessions: sessions)
				}
			}
			while !FileManager.default.fileExists(atPath: directory + "/openssh-done") {
				try await clock.sleep(for: .milliseconds(20))
			}
			#expect(await sessions.value >= 4)
			work.cancelAll()
			try await work.waitForAll()
		}
		try await node.withTCPListener(at: endpoint) { _ in }
		try "joined".write(to: URL(filePath: directory + "/swift-done"), atomically: true, encoding: .utf8)
	}
}

private struct NativeSSHReady: Codable {
	let ip: String
	let port: Int
	let hostKey: String
}

private actor NativeSessionCount {
	var value = 0
	func increment() {
		value += 1
	}
}

private struct NativeSSHHandler: SSHConnectionHandler {
	let knownPeer: Bool
	let sessions: NativeSessionCount
	var authenticationMethods: NIOSSHAvailableUserAuthenticationMethods { [] }

	func authenticate(
		_ request: NIOSSHUserAuthenticationRequest
	) async throws(any Error) -> NIOSSHUserAuthenticationOutcome {
		if case .none = request.request, knownPeer { return .success }
		return .failure
	}

	func handle(_ session: SSHSession) async throws(any Error) {
		await sessions.increment()
		for try await event in session.events {
			switch event {
			case .request(let request):
				switch request.kind {
				case .execute(let command):
					try await request.reply(accepting: command == "echo")
					if command != "echo" {
						try await session.sendExitStatus(1)
						return
					}
				case .terminal, .shell: try await request.reply(accepting: true)
				case .environment, .subsystem: try await request.reply(accepting: false)
				}
			case .data(let bytes, let stderr):
				try await session.write(bytes, stderr: stderr)
			case .eof:
				try await session.sendExitStatus(0)
				try await session.finishSending()
				return
			case .closed: return
			case .resize, .signal: break
			}
		}
	}
}
