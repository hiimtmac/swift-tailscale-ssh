// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import NIOCore
import NIOSSH
import TailscaleSSH
import Testing

@Suite("SSH scoped session handles", .timeLimit(.minutes(1)))
struct SSHOwnershipTests {
	@Test("An escaped session handle cannot keep the borrowed transport alive")
	func escapedHandle() async throws(any Error) {
		let saved = SessionCapture()
		try await SSHFixture.withServer(makeHandler: { _ in SavingHandler(saved: saved) }) {
			node,
			endpoint,
			loop,
			host in
			try await SSHTestClient.withConnection(node: node, endpoint: endpoint, loop: loop, hostKey: host) {
				client in
				try await client.withSession { _, input in
					for try await _ in input { Issue.record("Unexpected data") }
				}
			}
			let session = try #require(await saved.value)
			await #expect(throws: SSHError.self) { try await session.write(ByteBuffer(string: "too late")) }
			// The connection released the inbound stream when the handler returned, so
			// the escaped handle neither reads events nor keeps NIO's stream past its loop.
			var events = session.events.makeAsyncIterator()
			let late = try await events.next()
			#expect(late == nil)
		}
	}
}

private struct SavingHandler: SSHConnectionHandler {
	let saved: SessionCapture
	var authenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .password }

	func authenticate(
		_ request: NIOSSHUserAuthenticationRequest
	) async throws(any Error) -> NIOSSHUserAuthenticationOutcome {
		try await EchoHandler().authenticate(request)
	}

	func handle(_ session: SSHSession) async throws(any Error) {
		await saved.save(session)
	}
}

private actor SessionCapture {
	var value: SSHSession?

	func save(_ session: SSHSession) {
		value = session
	}
}
