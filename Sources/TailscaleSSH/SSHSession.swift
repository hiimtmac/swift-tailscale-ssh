// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

public import NIOCore
import NIOSSH

/// One session channel, valid during its connection handler's `handle` call.
/// Consume events once and serialize application writes. Returning from the
/// handler closes this channel; it cannot keep the enclosing TCP owner alive.
public struct SSHSession: Sendable {
	public let events: SSHSessionEvents
	let channel: any Channel
	let handler: SessionEventHandler

	public func write(
		_ bytes: ByteBuffer,
		stderr: Bool = false
	) async throws(SSHError) {
		var bytes = bytes
		do {
			while let chunk = bytes.readSlice(length: min(bytes.readableBytes, 16_384)), chunk.readableBytes > 0 {
				try Task.checkCancellation()
				try await channel.writeAndFlush(
					SSHChannelData(type: stderr ? .stdErr : .channel, data: .byteBuffer(chunk))
				).get()
			}
		} catch {
			throw .wrapping(error)
		}
	}

	/// Sends output EOF once. Repeated calls await the same completion, while
	/// incoming data and channel requests remain available until the peer closes.
	public func finishSending() async throws(SSHError) {
		do {
			try await channel.eventLoop.flatSubmit { handler.finishSending() }.get()
		} catch {
			throw .wrapping(error)
		}
	}

	/// Closes the session channel. Closing after the peer already closed it succeeds.
	public func close() async throws(SSHError) {
		do {
			try await channel.close().get()
		} catch ChannelError.alreadyClosed {
			return
		} catch {
			throw .wrapping(error)
		}
	}

	public func sendExitStatus(_ status: UInt32) async throws(SSHError) {
		do {
			try await channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: Int(status))).get()
		} catch {
			throw .wrapping(error)
		}
	}
}
