// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Crypto
import NIOCore
import NIOSSH
@_spi(TestSupport) import Tailscale
import TailscaleSSH
import Testing

@Suite("SSH authorization and channel isolation", .timeLimit(.minutes(1)))
struct SSHFailureTests {
	@Test("An invalid SSH identification closes only that connection")
	func malformedIdentification() async throws(any Error) {
		try await SSHFixture.withServer(makeHandler: { _ in EchoHandler() }) { node, endpoint, loop, host in
			try await node.withTCPConnection(to: endpoint) { stream in
				do throws(NodeError) {
					try await stream.writeAll(Array("SSH-0.0-invalid\r\n".utf8))
					while let _ = try await stream.receive() {}
				} catch {
					#expect(error == .connectionReset)
				}
			}
			try await SSHTestClient.withConnection(node: node, endpoint: endpoint, loop: loop, hostKey: host) {
				client in
				try await client.withSession { channel, _ in try await channel.close().get() }
			}
		}
	}

	@Test("A connection that never authenticates is closed after the authentication timeout")
	func authenticationTimeout() async throws(any Error) {
		let limits = SSHLimits(authenticationTimeout: .milliseconds(200))
		try await SSHFixture.withServer(limits: limits, makeHandler: { _ in EchoHandler() }) {
			node,
			endpoint,
			_,
			_ in
			try await node.withTCPConnection(to: endpoint) { stream in
				// Send only the identification line, then stay silent.
				try await stream.writeAll(Array("SSH-2.0-idle\r\n".utf8))
				let started = ContinuousClock.now
				do throws(NodeError) {
					while let _ = try await stream.receive() {}
				} catch {
					#expect(error == .connectionReset)
				}
				#expect(ContinuousClock.now - started < .seconds(30))
			}
		}
	}

	@Test("Public-key authorization accepts only the configured key")
	func publicKey() async throws(any Error) {
		let allowed = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
		let other = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
		try await SSHFixture.withServer(makeHandler: { _ in KeyHandler(key: allowed.publicKey) }) {
			node,
			endpoint,
			loop,
			host in
			await #expect(throws: (any Error).self) {
				try await SSHTestClient.withConnection(
					node: node,
					endpoint: endpoint,
					loop: loop,
					hostKey: host,
					privateKey: other
				) { client in
					try await client.withSession { _, _ in Issue.record("Unapproved key opened a channel") }
				}
			}
			try await SSHTestClient.withConnection(
				node: node,
				endpoint: endpoint,
				loop: loop,
				hostKey: host,
				privateKey: allowed
			) { client in
				try await client.withSession { channel, _ in try await channel.close().get() }
			}
		}
	}

	@Test("Channel admission failure leaves the admitted channel usable")
	func admission() async throws(any Error) {
		try await SSHFixture.withServer(
			limits: .init(channelsPerConnection: 1),
			makeHandler: { _ in EchoHandler() }
		) { node, endpoint, loop, host in
			try await SSHTestClient.withConnection(node: node, endpoint: endpoint, loop: loop, hostKey: host) {
				client in
				try await client.withSession { channel, input in
					await #expect(throws: (any Error).self) {
						try await client.withSession { _, _ in Issue.record("Excess channel admitted") }
					}
					try await channel.writeAndFlush(
						SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(string: "still usable")))
					).get()
					try await channel.close(mode: .output).get()
					var result = ByteBuffer()
					for try await value in input {
						guard case .byteBuffer(var bytes) = value.data else { throw TestFailure.application }
						result.writeBuffer(&bytes)
					}
					#expect(String(buffer: result) == "still usable")
				}
			}
		}
	}

	@Test("Application errors close one channel without closing its connection")
	func applicationFailure() async throws(any Error) {
		try await SSHFixture.withServer(makeHandler: { _ in FailingHandler() }) { node, endpoint, loop, host in
			try await SSHTestClient.withConnection(node: node, endpoint: endpoint, loop: loop, hostKey: host) {
				client in
				try await client.withSession { channel, input in
					try await channel.triggerUserOutboundEvent(
						SSHChannelRequestEvent.ExecRequest(command: "fail", wantReply: false)
					).get()
					for try await _ in input { Issue.record("Failed channel returned data") }
				}
				try await client.withSession { channel, input in
					try await channel.writeAndFlush(
						SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(string: "success")))
					).get()
					try await channel.close(mode: .output).get()
					var result = ByteBuffer()
					for try await value in input {
						guard case .byteBuffer(var bytes) = value.data else { throw TestFailure.application }
						result.writeBuffer(&bytes)
					}
					#expect(String(buffer: result) == "success")
				}
			}
		}
	}

	@Test("Repeated output EOF preserves input until the peer half-closes")
	func outputEOF() async throws(any Error) {
		let (received, signal) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(1))
		defer { signal.finish() }
		try await SSHFixture.withServer(makeHandler: { _ in HalfCloseHandler(received: signal) }) {
			node,
			endpoint,
			loop,
			host in
			try await SSHTestClient.withConnection(node: node, endpoint: endpoint, loop: loop, hostKey: host) {
				client in
				try await client.withSession { channel, input in
					var response = ByteBuffer()
					for try await value in input {
						guard case .byteBuffer(var bytes) = value.data else { throw TestFailure.application }
						response.writeBuffer(&bytes)
					}
					#expect(String(buffer: response) == "output complete")
					try await channel.writeAndFlush(
						SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(string: "after EOF")))
					).get()
					try await channel.close(mode: .output).get()
					var values = received.makeAsyncIterator()
					#expect(await values.next() == "after EOF")
				}
			}
		}
	}
}

private struct KeyHandler: SSHConnectionHandler {
	let key: NIOSSHPublicKey
	var authenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .publicKey }

	func authenticate(
		_ request: NIOSSHUserAuthenticationRequest
	) async throws(any Error) -> NIOSSHUserAuthenticationOutcome {
		if request.username == "test", case .publicKey(let offered) = request.request, offered.publicKey == key {
			return .success
		}
		return .failure
	}

	func handle(_ session: SSHSession) async throws(any Error) {
		try await EchoHandler().handle(session)
	}
}

private struct FailingHandler: SSHConnectionHandler {
	var authenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .password }

	func authenticate(
		_ request: NIOSSHUserAuthenticationRequest
	) async throws(any Error) -> NIOSSHUserAuthenticationOutcome {
		try await EchoHandler().authenticate(request)
	}

	func handle(_ session: SSHSession) async throws(any Error) {
		for try await event in session.events {
			switch event {
			case .request: throw TestFailure.application
			case .data(let bytes, let stderr): try await session.write(bytes, stderr: stderr)
			case .eof, .closed: return
			case .resize, .signal: break
			}
		}
	}
}

private struct HalfCloseHandler: SSHConnectionHandler {
	let received: AsyncStream<String>.Continuation
	var authenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .password }

	func authenticate(
		_ request: NIOSSHUserAuthenticationRequest
	) async throws(any Error) -> NIOSSHUserAuthenticationOutcome {
		try await EchoHandler().authenticate(request)
	}

	func handle(_ session: SSHSession) async throws(any Error) {
		try await session.write(ByteBuffer(string: "output complete"))
		try await session.finishSending()
		try await session.finishSending()
		var result = ByteBuffer()
		for try await event in session.events {
			switch event {
			case .data(var bytes, _): result.writeBuffer(&bytes)
			case .eof:
				received.yield(String(buffer: result))
				return
			case .closed: throw TestFailure.application
			case .request, .resize, .signal: break
			}
		}
	}
}
