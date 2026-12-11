// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

public import NIOCore
public import NIOSSH

/// A connection handler that also serves `direct-tcpip` channels, the local TCP
/// forwarding behind `ssh -L` and `ssh -D` (RFC 4254 §7.2).
///
/// The adapter asks for the target before it accepts the channel, so a refusal
/// or a failed dial reaches the client as a failed channel open, as gliderssh's
/// `DirectTCPIPHandler` reports it. NIOSSH sends reason code 2 (connect failed)
/// for every refused open. Once open, bytes are copied both ways; each side's
/// end of input half-closes the other's output, and both close when both
/// directions have ended or the SSH connection closes. Forwarding channels
/// count toward ``SSHLimits/channelsPerConnection``.
@_spi(AdapterSupport) public protocol SSHLocalForwardingHandler: SSHConnectionHandler {
	/// Returns a connected stream to `request`'s target, or throws to refuse
	/// the channel. The adapter owns and closes the returned channel.
	func connect(
		_ request: SSHChannelType.DirectTCPIP
	) async throws(any Error) -> NIOAsyncChannel<ByteBuffer, ByteBuffer>
}

/// Carries a forwarding channel's bytes as plain buffers. Extended data has no
/// meaning on `direct-tcpip` and is dropped, as Go's x/crypto channel does.
final class ForwardedBytesHandler: ChannelDuplexHandler, Sendable {
	typealias InboundIn = SSHChannelData
	typealias InboundOut = ByteBuffer
	typealias OutboundIn = ByteBuffer
	typealias OutboundOut = SSHChannelData

	func channelRead(context: ChannelHandlerContext, data: NIOAny) {
		let message = unwrapInboundIn(data)
		guard case .channel = message.type, case .byteBuffer(let bytes) = message.data else { return }
		context.fireChannelRead(wrapInboundOut(bytes))
	}

	func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
		let bytes = unwrapOutboundIn(data)
		context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(bytes))), promise: promise)
	}
}
