// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

public enum SSHError: Error {
	case cancelled
	case closed
	case bufferLimit
	case channelLimit
	case unsupportedChannel
	case invalidPacketSize
	case alreadyReplied
	case transport(any Error)

	static func wrapping(_ error: any Error) -> Self {
		if let error = error as? Self { return error }
		if error is CancellationError { return .cancelled }
		return .transport(error)
	}
}
