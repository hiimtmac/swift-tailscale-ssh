// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

public import NIOSSH

/// Construct one handler per TCP connection. Authentication is ordered;
/// admitted session channels call `handle` concurrently in joined child tasks.
public protocol SSHConnectionHandler: Sendable {
	var authenticationMethods: NIOSSHAvailableUserAuthenticationMethods { get }

	func authenticate(
		_ request: NIOSSHUserAuthenticationRequest
	) async throws(any Error) -> NIOSSHUserAuthenticationOutcome

	func handle(_ session: SSHSession) async throws(any Error)
}
