// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import NIOCore
import NIOSSH

/// The NIO delegate never spawns tasks. Its connection owner consumes requests
/// serially, and closes/fails every pending promise on cancellation or failure.
final class AuthenticationBridge: NIOSSHServerUserAuthenticationDelegate, Sendable {
	struct Request: Sendable {
		let id: UInt64
		let value: NIOSSHUserAuthenticationRequest
	}

	struct State {
		var nextID: UInt64 = 0
		var pending: [UInt64: EventLoopPromise<NIOSSHUserAuthenticationOutcome>] = [:]
		var closed = false
		var authenticated = false
	}

	let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods
	let requests: AsyncStream<Request>
	let signal: AsyncStream<Request>.Continuation
	let state: NIOLoopBoundBox<State>
	let channel: any Channel
	let limit: Int

	init(
		channel: any Channel,
		methods: NIOSSHAvailableUserAuthenticationMethods,
		limit: Int
	) {
		self.channel = channel
		self.supportedAuthenticationMethods = methods
		self.limit = limit
		self.state = .makeBoxSendingValue(State(), eventLoop: channel.eventLoop)
		(requests, signal) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(limit))
	}

	func requestReceived(
		request: NIOSSHUserAuthenticationRequest,
		responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
	) {
		guard !state.value.closed, state.value.pending.count < limit else {
			responsePromise.fail(SSHError.bufferLimit)
			channel.close(promise: nil)
			return
		}
		let id = state.value.nextID
		state.value.nextID &+= 1
		state.value.pending[id] = responsePromise
		if case .enqueued = signal.yield(Request(id: id, value: request)) { return }
		stop()
		channel.close(promise: nil)
	}

	func complete(
		id: UInt64,
		outcome: NIOSSHUserAuthenticationOutcome
	) {
		if case .success = outcome { state.value.authenticated = true }
		state.value.pending.removeValue(forKey: id)?.succeed(outcome)
	}

	/// Read on the channel's event loop.
	var isAuthenticated: Bool { state.value.authenticated }

	func stop() {
		state.value.closed = true
		let pending = state.value.pending
		state.value.pending.removeAll()
		signal.finish()
		for promise in pending.values { promise.fail(SSHError.closed) }
	}
}
