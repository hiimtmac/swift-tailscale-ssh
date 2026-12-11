// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import NIOCore
import NIOEmbedded
import NIOSSH
@testable import TailscaleSSH
import Testing

@Suite("SSH authentication ownership")
struct AuthenticationTests {
	@Test("Outstanding authentication is bounded and closure fails pending decisions")
	func outstandingLimit() throws(any Error) {
		let channel = EmbeddedChannel()
		let auth = AuthenticationBridge(channel: channel, methods: .password, limit: 2)
		let first = channel.eventLoop.makePromise(of: NIOSSHUserAuthenticationOutcome.self)
		let second = channel.eventLoop.makePromise(of: NIOSSHUserAuthenticationOutcome.self)
		let overflow = channel.eventLoop.makePromise(of: NIOSSHUserAuthenticationOutcome.self)
		let request = NIOSSHUserAuthenticationRequest(
			username: "test",
			serviceName: "ssh-connection",
			request: .none
		)
		auth.requestReceived(request: request, responsePromise: first)
		auth.requestReceived(request: request, responsePromise: second)
		auth.requestReceived(request: request, responsePromise: overflow)
		#expect(auth.state.value.pending.count == 2)
		#expect(throws: SSHError.self) { try overflow.futureResult.wait() }
		auth.stop()
		#expect(auth.state.value.pending.isEmpty)
		#expect(throws: SSHError.self) { try first.futureResult.wait() }
		#expect(throws: SSHError.self) { try second.futureResult.wait() }
		auth.complete(id: 0, outcome: .success)
		_ = try channel.finish(acceptAlreadyClosed: true)
	}

	@Test("Authentication requests retain arrival order")
	func order() async throws(any Error) {
		let loop = NIOAsyncTestingEventLoop()
		let channel = NIOAsyncTestingChannel(loop: loop)
		let auth = try await loop.submit {
			let auth = AuthenticationBridge(channel: channel, methods: .password, limit: 4)
			for name in ["first", "second", "third"] {
				let promise = loop.makePromise(of: NIOSSHUserAuthenticationOutcome.self)
				auth.requestReceived(
					request: .init(username: name, serviceName: "ssh-connection", request: .none),
					responsePromise: promise
				)
			}
			return auth
		}.get()
		var iterator = auth.requests.makeAsyncIterator()
		for name in ["first", "second", "third"] {
			let request = try #require(await iterator.next())
			#expect(request.value.username == name)
			try await loop.submit { auth.complete(id: request.id, outcome: .success) }.get()
		}
		try await loop.submit { auth.stop() }.get()
		#expect(await iterator.next() == nil)
		_ = try await channel.finish()
		await loop.shutdownGracefully()
	}
}
