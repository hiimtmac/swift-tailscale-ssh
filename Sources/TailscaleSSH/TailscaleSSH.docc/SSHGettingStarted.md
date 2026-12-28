# Getting started with SSH services

Serve an SSH application from a tailnet node: choose host keys and an authentication policy, then handle each session as an async event stream.

## Overview

SSH carries several independent *channels* over one encrypted, authenticated connection. A client typically opens a *session* channel and sends requests on it: a pseudo-terminal (PTY) description, a shell or a command, window-size changes and signals. `TailscaleSSH` binds SwiftNIO SSH, which implements the encryption, key exchange, user-authentication messages and channel multiplexing, to the node's userspace TCP listener.

The adapter is for in-process applications such as admin consoles or interactive tools. It does not log users into the operating system, start a shell process or allocate an OS pseudo-terminal: accepting a PTY request only tells your handler about the client's terminal. Managed Tailscale SSH policy, SFTP and port forwarding are not part of this product. Terminal rendering belongs to the application.

## Add the dependency

Select the `TailscaleSSH` product from `swift-tailscale-ssh`. Core consumers neither resolve nor link the SSH provider. The provider is a fork of SwiftNIO SSH based on upstream `main` after release 0.15.5 (`562fcd45`), `hiimtmac/swift-nio-ssh` branch `fix-channel-eof` at `b5ec5b2a4de9293e4076c0df8c6d026d15508ed3`, that corrects the channel EOF state machine (see <doc:SSHSessionChannels#End-of-file-and-close>). This package pins it. Host keys and handler requests use `NIOSSH` types, so a target that implements a handler also depends on the `NIOSSH` product of that same fork and revision. If another dependency requires `apple/swift-nio-ssh`, mirror it to the fork, because a package graph cannot contain two `NIOSSH` modules.

## Implement a connection handler

The server calls your factory once per accepted TCP connection with an ``SSHConnectionContext``: the node, the local and remote endpoints, the peer's ``SSHConnectionContext/peer`` information when the node knows it, and its ``SSHConnectionContext/identity``: the device, its owning tailnet user and its granted capabilities. Authorize SSH users by that tailnet user; ``SSHConnectionContext/init(node:localEndpoint:remoteEndpoint:peer:identity:)`` builds a context for testing a factory. The returned ``SSHConnectionHandler`` decides authentication and handles sessions:

```swift
struct EchoHandler: SSHConnectionHandler {
    let context: SSHConnectionContext
    let authorizedKey: NIOSSHPublicKey

    var authenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .publicKey }

    func authenticate(_ request: NIOSSHUserAuthenticationRequest) async throws
        -> NIOSSHUserAuthenticationOutcome {
        // A known tailnet peer presenting the authorized key.
        guard context.peer != nil, case .publicKey(let offered) = request.request,
              offered.publicKey == authorizedKey
        else { return .failure }
        return .success
    }

    func handle(_ session: SSHSession) async throws {
        for try await event in session.events {
            switch event {
            case .request(let request):
                if request.wantsReply { try await request.reply(accepting: true) }
            case .data(let bytes, _):
                try await session.write(bytes)
            case .eof:
                try await session.finishSending()
            default:
                break
            }
        }
    }
}
```

Authentication is always explicit. The tailscale-rs example accepts SSH `none` authentication from any known tailnet peer and rejects unknown addresses; you can choose that policy too, but it is never a default. Tailnet network access and SSH user authorization are separate decisions. Authentication requests on one connection are answered in order.

## Run the server

```swift
let server = SSHServer(at: endpoint, hostKeys: [hostKey])
try await server.run(node: node, on: eventLoops) { context in
    EchoHandler(context: context, authorizedKey: clientKey)
}
```

Host keys are `NIOSSHPrivateKey` values you create and store; the adapter adds no key store. ``SSHServer/run(node:on:onListening:makeHandler:)`` runs until it is cancelled or the listener fails. ``SSHLimits`` bounds simultaneous connections (64), sessions per connection (16), pending authentication requests (16) and each session's queued events (256 events, 2.25 MiB). A connection that has not authenticated within ``SSHLimits/authenticationTimeout`` (60 seconds by default; OpenSSH's `LoginGraceTime` is 120 seconds) is closed, so idle peers cannot hold every connection slot. ``SSHServer/handle(stream:node:on:makeHandler:)`` serves one stream you accepted yourself.

## Shut down

Cancelling `run` closes and joins every connection, authentication call and session handler. It never shuts down the node or the event-loop group. Cancellation is cooperative: your `authenticate` and `handle` must let cancellation unwind their work, and an application loop that ignores it keeps shutdown waiting.

Apart from ``SSHLimits/authenticationTimeout``, which closes a connection that has not authenticated in time, the adapter installs no idle or session deadline: an authenticated idle connection keeps its admission slot until it closes or the server stops. Apply your own clock-driven deadline around `handle` or `authenticate` if you need one. A peer that closes TCP without an SSH disconnect message still releases its slot.

## Example

The example servers in `../swift-tailscale-examples/shared` expose SSH admin commands built on this product.

## Serving streams without a node

An application can also serve SSH on Tailcat streams, which have no tailnet node. `SSHServer.handle(stream:on:handler:)` (`@_spi(AdapterSupport)`) serves one stream with an already constructed handler; the caller supplies its own peer context. ``SSHServer/handle(stream:node:on:makeHandler:)`` builds the node context and then uses it, so node connections are served exactly as before.

A handler that also adopts `SSHLocalForwardingHandler` (`@_spi(AdapterSupport)`) serves `direct-tcpip` channels: the adapter calls its `connect(_:)` with the requested target before accepting the channel, so a throw refuses the open (NIOSSH reports reason 2, connect failed), and then copies bytes both ways, half-closing each direction at its end of input. Forwarding channels count toward the per-connection channel limit. Other handlers refuse every forwarding channel.
