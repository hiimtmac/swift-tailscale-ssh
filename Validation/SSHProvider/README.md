# SwiftNIO SSH EOF reproducer

`Tests/EOFTests.swift` is a project-authored reproducer for the half-close EOF transitions that the reviewed swift-nio-ssh fork corrects. `probe.py` builds it in an isolated package against a stock checkout, the stock checkout with [`nio-ssh-half-close.patch`](nio-ssh-half-close.patch), or the exact production fork. Production resolution is never changed.

From this package's root, one build at a time:

```sh
python3 Validation/SSHProvider/probe.py            # stock provider: both EOF tests fail
python3 Validation/SSHProvider/probe.py --patched  # stock provider plus the patch: pass
python3 Validation/SSHProvider/probe.py --fork     # the exact production fork: pass
```

The probe reuses this package's language settings and starts from the core's reviewed `Package.resolved` pins (or the lockfile a local build of this package left). In stock swift-nio-ssh, `ChildChannelStateMachine.sendChannelEOF` accepts `halfClosedLocal` and rejects `halfClosedRemote`; these are reversed. After the peer's EOF, the first local EOF must move from `halfClosedRemote` to `quiescent`, and a second local EOF must be rejected. Replace the fork only after an upstream release includes the correction and passes this reproducer, the SSH consumer suite and the live direct/DERP checks.
