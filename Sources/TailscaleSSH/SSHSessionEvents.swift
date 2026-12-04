// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

public import NIOCore

/// A single-consumer event sequence. Consuming events releases adapter capacity;
/// NIO read demand also applies SSH channel flow control to byte input.
public struct SSHSessionEvents: AsyncSequence, Sendable {
	public typealias Element = SSHSessionEvent
	let input: NIOAsyncChannelInboundStream<SSHSessionEvent>
	let handler: SessionEventHandler

	public func makeAsyncIterator() -> AsyncIterator {
		AsyncIterator(input: input.makeAsyncIterator(), handler: handler)
	}

	public struct AsyncIterator: AsyncIteratorProtocol {
		var input: NIOAsyncChannelInboundStream<SSHSessionEvent>.AsyncIterator
		let handler: SessionEventHandler

		public mutating func next() async throws(SSHError) -> SSHSessionEvent? {
			do {
				guard let event = try await input.next(isolation: #isolation) else { return nil }
				let handler = self.handler
				try await handler.channel.eventLoop.submit { handler.consumed(event) }.get()
				return event
			} catch {
				throw .wrapping(error)
			}
		}
	}
}
