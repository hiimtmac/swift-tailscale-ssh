// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

public import NIOCore
import Synchronization

/// A single-consumer event sequence. Consuming events releases adapter capacity;
/// NIO read demand also applies SSH channel flow control to byte input.
///
/// Events are available during the connection handler's `handle` call. A copy
/// of the sequence that outlives that call yields no events. Iterate within the
/// call; an iterator must not outlive it.
public struct SSHSessionEvents: AsyncSequence, Sendable {
	public typealias Element = SSHSessionEvent
	let source: SessionEventSource
	let handler: SessionEventHandler

	init(input: NIOAsyncChannelInboundStream<SSHSessionEvent>, handler: SessionEventHandler) {
		source = SessionEventSource(input)
		self.handler = handler
	}

	public func makeAsyncIterator() -> AsyncIterator {
		AsyncIterator(input: source.stream()?.makeAsyncIterator(), handler: handler)
	}

	public struct AsyncIterator: AsyncIteratorProtocol {
		/// Nil when the sequence was iterated after its `handle` call ended.
		var input: NIOAsyncChannelInboundStream<SSHSessionEvent>.AsyncIterator?
		let handler: SessionEventHandler

		public mutating func next() async throws(SSHError) -> SSHSessionEvent? {
			do {
				guard let event = try await input?.next(isolation: #isolation) ?? nil else { return nil }
				let handler = self.handler
				try await handler.channel.eventLoop.submit { handler.consumed(event) }.get()
				return event
			} catch {
				throw .wrapping(error)
			}
		}
	}
}

/// One session's inbound stream, shared by every copy of its event sequence.
///
/// Releasing NIO's inbound stream away from the channel's event loop schedules
/// work on that loop, which fails once the loop has shut down (and NIO will make
/// that a crash). The connection therefore ends the source when the handler's
/// `handle` call returns, releasing the stream while the loop runs. Copies of
/// the sequence then yield no events, so an escaped session handle cannot keep
/// the stream past the loop.
final class SessionEventSource: Sendable {
	private let input: Mutex<NIOAsyncChannelInboundStream<SSHSessionEvent>?>

	init(_ input: NIOAsyncChannelInboundStream<SSHSessionEvent>) {
		self.input = Mutex(input)
	}

	/// The stream, or nil once the `handle` call has ended.
	func stream() -> NIOAsyncChannelInboundStream<SSHSessionEvent>? {
		input.withLock { $0 }
	}

	/// Releases the stream here; later iterators yield no events.
	func end() {
		let released = input.withLock { $0.take() }
		_ = consume released
	}
}
