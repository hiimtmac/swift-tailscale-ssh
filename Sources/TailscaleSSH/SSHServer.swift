// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

public import Logging
public import NIOCore
public import NIOSSH
@_spi(AdapterSupport) public import Tailscale
@_spi(AdapterSupport) public import TailscaleNIO

/// Generic in-process SSH services. The caller owns the node, event loops and
/// host keys; each accepted connection receives a freshly constructed handler.
public struct SSHServer: Sendable {
	public let endpoint: SocketEndpoint
	public let hostKeys: [NIOSSHPrivateKey]
	public let limits: SSHLimits
	public let logger: Logger

	public init(
		at endpoint: SocketEndpoint,
		hostKeys: [NIOSSHPrivateKey],
		limits: SSHLimits = .init(),
		logger: Logger = .current
	) {
		precondition(!hostKeys.isEmpty)
		self.endpoint = endpoint
		self.hostKeys = hostKeys
		self.limits = limits
		self.logger = logger
	}

	public func run<Handler: SSHConnectionHandler>(
		node: TailscaleNode,
		on eventLoopGroup: any EventLoopGroup,
		onListening: @Sendable (SocketEndpoint) async -> Void = { _ in },
		makeHandler: @escaping @Sendable (SSHConnectionContext) async throws(any Error) -> Handler
	) async throws(SocketScopeError<any Error>) {
		// Listens again after a node restart closes the listener.
		try await node.withTCPListenerAcrossRestarts(at: endpoint) { listener in
			let boundEndpoint = listener.localEndpoint
			try await listener.acceptor.serveConnections(
				workers: limits.connections,
				onStarted: { await onListening(boundEndpoint) },
				onConnectionFailure: { failure in
					logger.debug("SSH connection ended", metadata: ["error": "\(failure)"])
				},
				onCleanupFailure: { failure, cleanup in
					logger.info(
						"SSH cleanup failed",
						metadata: ["error": "\(failure)", "cleanup": "\(cleanup)"]
					)
				},
				connection: { stream throws(ChannelBridgeFailure) in
					try await handle(
						stream: stream,
						node: node,
						on: eventLoopGroup.next(),
						makeHandler: makeHandler
					)
				}
			)
		}
	}

	/// Serves one already-owned stream; useful when applications own admission.
	public func handle<Handler: SSHConnectionHandler>(
		stream: borrowing TCPStream,
		node: TailscaleNode,
		on eventLoop: any EventLoop,
		makeHandler: @Sendable (SSHConnectionContext) async throws(any Error) -> Handler
	) async throws(ChannelBridgeFailure) {
		let handler: Handler
		do {
			let context = try await SSHConnectionContext(
				node: node,
				localEndpoint: stream.localEndpoint,
				remoteEndpoint: stream.remoteEndpoint,
				peer: node.peer(tailnetIP: stream.remoteEndpoint.address),
				identity: node.whoIs(stream.remoteEndpoint)
			)
			handler = try await makeHandler(context)
		} catch {
			throw .application(error)
		}
		try await handle(stream: stream, on: eventLoop, handler: handler)
	}

	/// Serves one stream with an already constructed handler, without a
	/// tailnet node: SSH can also run on Tailcat streams and
	/// supplies its own peer context.
	@_spi(AdapterSupport) public func handle<Handler: SSHConnectionHandler>(
		stream: borrowing TCPStream,
		on eventLoop: any EventLoop,
		handler: Handler
	) async throws(ChannelBridgeFailure) {
		try await TCPChannelBridge(limits: .init(pendingWriteBytes: 1_048_576)).withChannel(
			stream: stream,
			on: eventLoop,
			setup: { channel in
				channel.eventLoop.makeCompletedFuture {
					// SSH EOF belongs to a session child. A TCP FIN ends the
					// entire SSH transport and must release its admission slot.
					guard let options = channel.syncOptions else { throw ChannelError.operationUnsupported }
					try options.setOption(ChannelOptions.allowRemoteHalfClosure, value: false)
					let connection = SSHConnection(
						channel: channel,
						methods: handler.authenticationMethods,
						limits: limits,
						logger: logger,
						forwards: handler is any SSHLocalForwardingHandler
					)
					var configuration = SSHServerConfiguration(
						hostKeys: hostKeys,
						userAuthDelegate: connection.authentication
					)
					// RFC 4253 §6.1 minimum, below NIOSSH's 128 KiB default; SSHLimits' byte budget assumes it.
					configuration.maximumPacketSize = 32_768
					let ssh = NIOSSHHandler(role: .server(configuration), allocator: channel.allocator) { child, type in
						connection.accept(channel: child, type: type)
					}
					// Install lifecycle first so partial setup also receives removal.
					try channel.pipeline.syncOperations.addHandler(connection)
					try channel.pipeline.syncOperations.addHandler(ssh, position: .before(connection))
					let deadline = channel.eventLoop.scheduleTask(in: TimeAmount(limits.authenticationTimeout)) {
						guard !connection.authentication.isAuthenticated else { return }
						logger.debug("SSH authentication timed out")
						channel.close(promise: nil)
					}
					channel.closeFuture.whenComplete { _ in deadline.cancel() }
					return connection
				}
			},
			body: { connection in try await connection.run(handler) }
		)
	}
}
