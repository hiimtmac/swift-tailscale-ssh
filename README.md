# swift-tailscale-ssh

[![Swift version compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fhiimtmac%2Fswift-tailscale-ssh%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/hiimtmac/swift-tailscale-ssh)
[![Platform compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fhiimtmac%2Fswift-tailscale-ssh%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/hiimtmac/swift-tailscale-ssh)

Accept SSH sessions over tailnet TCP with application-supplied authentication. The adapter pins its reviewed NIOSSH provider. [Getting started](Sources/TailscaleSSH/TailscaleSSH.docc/SSHGettingStarted.md).

## Pin a revision

This package has no tagged releases. It pins a SwiftNIO SSH fork by revision for the fix proposed in [apple/swift-nio-ssh#267](https://github.com/apple/swift-nio-ssh/pull/267), and SwiftPM does not let a tagged package do that. Depend on the exact commit you tested:

```swift
.package(url: "https://github.com/hiimtmac/swift-tailscale-ssh.git", revision: "<commit>"),
```

The adapter selects the fork itself, so your package does not need to pin it.

[Third-party notices](THIRD-PARTY-NOTICES.md)
