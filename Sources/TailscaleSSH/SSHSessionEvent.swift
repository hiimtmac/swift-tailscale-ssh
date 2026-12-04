// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

public import NIOCore
public import NIOSSH

/// Ordered events for one SSH session. EOF closes only the peer's sending side.
public enum SSHSessionEvent: Sendable {
	case data(ByteBuffer, stderr: Bool)
	case request(SSHRequest)
	case resize(SSHChannelRequestEvent.WindowChangeRequest)
	case signal(String)
	case eof
	case closed

	var byteCount: Int {
		switch self {
		case .data(let bytes, _): bytes.readableBytes
		case .request(let request): request.byteCount
		case .signal(let name): name.utf8.count
		case .resize, .eof, .closed: 0
		}
	}
}
