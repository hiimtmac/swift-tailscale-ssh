// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

public import NIOSSH

/// An application request. Reply once to requests with `wantsReply == true`.
/// Replies are emitted in arrival order even when decisions complete out of order.
public struct SSHRequest: Sendable {
	public enum Kind: Sendable {
		case terminal(SSHChannelRequestEvent.PseudoTerminalRequest)
		case shell
		case execute(String)
		case environment(name: String, value: String)
		case subsystem(String)
	}

	public let kind: Kind
	public let wantsReply: Bool
	private let response: @Sendable (Bool) async throws(SSHError) -> Void

	init(
		kind: Kind,
		wantsReply: Bool,
		response: @escaping @Sendable (Bool) async throws(SSHError) -> Void
	) {
		self.kind = kind
		self.wantsReply = wantsReply
		self.response = response
	}

	public func reply(accepting: Bool) async throws(SSHError) {
		try await response(accepting)
	}

	var byteCount: Int {
		switch kind {
		case .terminal(let terminal): terminal.term.utf8.count
		case .shell: 0
		case .execute(let command), .subsystem(let command): command.utf8.count
		case .environment(let name, let value): name.utf8.count + value.utf8.count
		}
	}
}
