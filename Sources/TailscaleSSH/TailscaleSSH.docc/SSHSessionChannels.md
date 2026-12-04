# Session channels, flow control and ownership

How SSH session events reach your handler in order, how input is bounded and how connections, sessions and the TCP stream are owned.

## Overview

Each admitted session channel calls your handler's `handle(_:)` once, in a child task of its connection. Several sessions on one connection run concurrently. The ``SSHSession`` value is valid for the duration of that call: returning closes the channel, and a copied session cannot keep the connection or its TCP stream alive.

## Ownership

- ``SSHServer/run(node:on:onListening:makeHandler:)`` owns the listener and one child task per connection.
- Each connection scope owns its authentication work and its session child tasks. The TCP stream stays borrowed from the enclosing socket scope; the `TailscaleNIO` channel bridge joins its pumps before the stream is released.
- Returning, throwing or cancellation closes and joins everything a scope owns, without touching the caller's node or event-loop group.
- SwiftNIO SSH's `SSHServerConfiguration` is not `Sendable`. It and the provider delegates are created on the connection's event loop, and work crosses to your async code through checked, bounded handoffs.

Failures stay with their owner: a failed establishment affects one connection; a failed session handler closes its own channel; a listener failure ends `run`.

## Events

``SSHSession/events`` is a single-consumer sequence of ``SSHSessionEvent``:

| Event | Meaning |
| --- | --- |
| `data(_:stderr:)` | Bytes from the client, in order |
| `request(_:)` | A PTY, shell, exec, environment or subsystem request |
| `resize(_:)` | A window-change request with the full 32-bit wire dimensions |
| `signal(_:)` | A signal name sent by the client |
| `eof` | The client finished sending; you can still write |
| `closed` | The channel closed |

Reply exactly once to each ``SSHRequest`` whose `wantsReply` is true, with ``SSHRequest/reply(accepting:)``. Replies are sent in the order the requests arrived, even when your decisions complete out of order. Replying twice throws ``SSHError/alreadyReplied``.

## Output

``SSHSession/write(_:stderr:)`` sends standard output or standard error in chunks of at most 16 KiB and returns when they are written. ``SSHSession/sendExitStatus(_:)`` reports a command's exit status.

## End of file and close

SSH EOF is per direction. ``SSHSession/finishSending()`` sends EOF once; repeated calls await the same completion, and incoming data and requests stay available until the client closes. Receiving `eof` likewise leaves your output open. ``SSHSession/close()`` closes the whole channel and succeeds if the client already closed it.

Stock SwiftNIO SSH 0.15.1 rejected the first local EOF after the peer's EOF as out of sequence, and would have accepted a second one. The selected fork swaps those two state-machine cases; regression tests cover bidirectional and duplicate EOF.

The TCP connection behaves differently from its sessions. The connection's channel disables remote half-closure, so a TCP FIN ends the whole SSH connection and frees its admission slot; session channels enable half-closure for SSH EOF. With the bridge's default on the connection, completed connections lingered until all 64 admission slots were taken.

## Flow control and bounds

Input has three separate bounds:

1. **SSH channel credit.** SwiftNIO SSH advertises a 2 MiB receive window with a 32 KiB maximum packet size.
2. **Adapter queues.** Each session queues at most ``SSHLimits/pendingEvents`` events and ``SSHLimits/pendingBytes`` bytes. Consuming events frees capacity, and NIO read demand turns that into SSH flow control. Overflowing the queue fails the session with ``SSHError/bufferLimit``; events are never dropped.
3. **Transport buffers.** The bridge bounds queued TCP writes per connection.

The provider can deliver its whole 2 MiB window before one read-complete callback, so the default queue holds 2.25 MiB: the full window plus eight 32 KiB packets of headroom. Smaller limits deliberately reject larger bursts, and a flood of tiny packets or control events can reach the event cap first. NIO resumes reads only strictly below its low watermark, so the adapter uses a low watermark of one; zero would stop input after the first full queue. One slow session does not stall another session's input.

The adapter rejects a session whose peer advertises a maximum packet size of zero, with ``SSHError/invalidPacketSize``, before the session is published. With zero, pending writes could be split into empty packets forever. One-byte and ordinary packet sizes are accepted. This matches russh 0.65.0, the SSH library tailscale-rs uses.

Only session channels are accepted (others fail with ``SSHError/unsupportedChannel``), at most ``SSHLimits/channelsPerConnection`` at a time (``SSHError/channelLimit``).

## Reference behavior

tailscale-rs (pinned at `a2a56c41b1db72d50d59d71d35c6669ff9639d14`; the current selection is in `Benchmarks/RustReference/upstream.json`) serves SSH through its `serve_ssh` helper and `ChannelServer`. The helper spawns a task per accepted TCP stream; `ChannelServer` keeps a channel-ID map, unbounded event queues and owned task sets, and copies data into `Vec<u8>` events. Its SSH files have no unit tests; this target's behavioral tests are project-authored, and a separate Rust process built from the original `serve_ssh` and `ChannelServer` is the comparison peer.

Swift keeps the observable behavior with joined child task groups, event-loop isolated provider state, bounded queues and NIO byte buffers. One difference is deliberate:

**SSH1 — terminal dimensions.** Swift passes PTY and window-change dimensions to the application as the full 32-bit wire values. Rust's `ChannelServer` narrows its `Resize` event to 16 bits for its terminal-helper consumer. The generic API keeps the wire values so applications own any rendering-specific conversion. Go is not involved: this is the application-facing API of an SSH server, not Tailscale wire behavior. Scope: resize and PTY events only.

PTY, shell, resize and unsupported-request replies are checked against the Rust reference and OpenSSH rather than inferred from Rust callback return values.
