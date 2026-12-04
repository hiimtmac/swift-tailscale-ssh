// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import NIOCore
import NIOSSH
@_spi(TestSupport) import Tailscale
@_spi(AdapterSupport) import TailscaleNIO
import Testing

struct SSHTestClient: Sendable {
	let channel: any Channel
	let handler: NIOLoopBound<NIOSSHHandler>

	static func withConnection(
		node: TailscaleNode,
		endpoint: SocketEndpoint,
		loop: any EventLoop,
		hostKey: NIOSSHPublicKey,
		password: String = "secret",
		privateKey: NIOSSHPrivateKey? = nil,
		body: @Sendable (Self) async throws(any Error) -> Void
	) async throws(any Error) {
		try await node.withTCPConnection(to: endpoint) { stream in
			try await TCPChannelBridge().withChannel(
				stream: stream,
				on: loop,
				setup: { channel in
					loop.makeCompletedFuture {
						let auth = TestClientAuthentication(
							channel: channel,
							hostKey: hostKey,
							password: password,
							privateKey: privateKey
						)
						let handler = NIOSSHHandler(
							role: .client(.init(userAuthDelegate: auth, serverAuthDelegate: auth)),
							allocator: channel.allocator,
							inboundChildChannelInitializer: nil
						)
						try channel.pipeline.syncOperations.addHandler(handler)
						try channel.pipeline.syncOperations.addHandler(TestClientErrorHandler())
						return Self(channel: channel, handler: NIOLoopBound(handler, eventLoop: loop))
					}
				},
				body: body
			)
		}
	}

	func withSession(
		type: SSHChannelType = .session,
		body: @Sendable (any Channel, NIOAsyncChannelInboundStream<SSHChannelData>) async throws(any Error) -> Void
	) async throws(any Error) {
		let connection = try await channel.eventLoop.flatSubmit {
			let result = self.channel.eventLoop.makePromise(of: (any Channel).self)
			let value = NIOLoopBoundBox<NIOAsyncChannel<SSHChannelData, SSHChannelData>?>(
				nil,
				eventLoop: self.channel.eventLoop
			)
			self.handler.value.createChannel(result, channelType: type) { child, _ in
				child.eventLoop.makeCompletedFuture {
					try child.syncOptions?.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
					value.value = try NIOAsyncChannel(
						wrappingChannelSynchronously: child,
						configuration: .init(isOutboundHalfClosureEnabled: false)
					)
				}
			}
			return result.futureResult.flatMapThrowing { _ in try #require(value.value) }
		}.get()
		try await connection.executeThenClose { input, _ in
			try await body(connection.channel, input)
			connection.channel.close(promise: nil)
			try await connection.channel.closeFuture.get()
		}
	}
}

final class TestClientAuthentication: NIOSSHClientUserAuthenticationDelegate,
	NIOSSHClientServerAuthenticationDelegate, Sendable
{
	let attempts: NIOLoopBoundBox<Int>
	let hostKey: NIOSSHPublicKey
	let password: String
	let privateKey: NIOSSHPrivateKey?

	init(
		channel: any Channel,
		hostKey: NIOSSHPublicKey,
		password: String,
		privateKey: NIOSSHPrivateKey?
	) {
		self.attempts = .makeBoxSendingValue(0, eventLoop: channel.eventLoop)
		self.hostKey = hostKey
		self.password = password
		self.privateKey = privateKey
	}

	func nextAuthenticationType(
		availableMethods: NIOSSHAvailableUserAuthenticationMethods,
		nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
	) {
		attempts.value += 1
		guard attempts.value <= 1 else {
			nextChallengePromise.fail(TestFailure.rejected)
			return
		}
		if let privateKey {
			nextChallengePromise.succeed(
				.init(
					username: "test",
					serviceName: "ssh-connection",
					offer: .privateKey(.init(privateKey: privateKey))
				)
			)
		} else {
			nextChallengePromise.succeed(
				.init(username: "test", serviceName: "ssh-connection", offer: .password(.init(password: password)))
			)
		}
	}

	func validateHostKey(
		hostKey: NIOSSHPublicKey,
		validationCompletePromise: EventLoopPromise<Void>
	) {
		if hostKey == self.hostKey {
			validationCompletePromise.succeed(())
		} else {
			validationCompletePromise.fail(TestFailure.hostKey)
		}
	}
}

enum TestFailure: Error { case rejected, hostKey, application }

final class TestClientErrorHandler: ChannelInboundHandler, Sendable {
	typealias InboundIn = ByteBuffer

	func errorCaught(
		context: ChannelHandlerContext,
		error: any Error
	) {
		context.close(promise: nil)
	}
}
