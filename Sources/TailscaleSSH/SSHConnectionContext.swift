// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

@_spi(AdapterSupport) public import Tailscale

/// What the server knows about one accepted TCP connection, passed to the
/// connection-handler factory before SSH authentication begins.
public struct SSHConnectionContext: Sendable {
	public let node: TailscaleNode
	public let localEndpoint: SocketEndpoint
	public let remoteEndpoint: SocketEndpoint
	/// The tailnet peer that owns the remote address, when the node knows it.
	public let peer: NodeInfo?
	/// The remote device, its owning tailnet user and the capabilities the
	/// tailnet policy grants it toward this node, as the node's `whoIs` reports
	/// them. Nil when no node owns the address or control has not sent its
	/// owner's profile. Authorize SSH users by the tailnet user, not the device.
	public let identity: PeerIdentity?

	/// Creates a context, for example to test a handler factory without a
	/// listener. ``SSHServer`` builds one for each accepted connection.
	public init(
		node: TailscaleNode,
		localEndpoint: SocketEndpoint,
		remoteEndpoint: SocketEndpoint,
		peer: NodeInfo?,
		identity: PeerIdentity?
	) {
		self.node = node
		self.localEndpoint = localEndpoint
		self.remoteEndpoint = remoteEndpoint
		self.peer = peer
		self.identity = identity
	}
}
