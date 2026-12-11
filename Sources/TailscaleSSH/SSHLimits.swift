// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

/// Bounds adapter-owned work. NIOSSH separately bounds protocol packets and
/// receive windows; application-owned storage is not included in these limits.
/// The defaults accommodate its complete 2 MiB buffered read burst plus eight
/// 32 KiB packets of headroom. Smaller limits deliberately reject larger bursts;
/// a flood of tiny data or control events can still reach the event count cap.
/// A connection that has not authenticated within `authenticationTimeout` is
/// closed, so idle peers cannot hold every connection slot (OpenSSH's
/// `LoginGraceTime` defaults to 120 s).
public struct SSHLimits: Sendable {
	public let connections: Int
	public let channelsPerConnection: Int
	public let pendingAuthentication: Int
	public let pendingEvents: Int
	public let pendingBytes: Int
	public let authenticationTimeout: Duration

	public init(
		connections: Int = 64,
		channelsPerConnection: Int = 16,
		pendingAuthentication: Int = 16,
		pendingEvents: Int = 256,
		pendingBytes: Int = 2_359_296,  // 2 MiB plus 8 × 32 KiB.
		authenticationTimeout: Duration = .seconds(60)
	) {
		precondition(connections > 0 && channelsPerConnection > 0 && pendingAuthentication > 0)
		precondition(pendingEvents > 0 && pendingBytes > 0 && authenticationTimeout > .zero)
		self.connections = connections
		self.channelsPerConnection = channelsPerConnection
		self.pendingAuthentication = pendingAuthentication
		self.pendingEvents = pendingEvents
		self.pendingBytes = pendingBytes
		self.authenticationTimeout = authenticationTimeout
	}
}
