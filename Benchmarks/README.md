# SSH measurements

This development-only package measures allocations and elapsed time for the Swift SSH client and server over real local userspace TCP. It reuses the root fixtures; production libraries have no benchmark dependency. The positive control must observe a 64 KiB allocation. Every exchange verifies bytes and EOF.

Build one package at a time:

```sh
swift test --build-system native --package-path Benchmarks \
  --scratch-path .build/validation/e1b62b954cab/packages/test-release \
  --no-parallel -c release
```

Run the emitted `swift-tailscale-ssh-benchmarksPackageTests.xctest` with `SWIFT_TAILSCALE_SSH_ALLOCATIONS=1` and `LD_PRELOAD` pointing at that build's `libMallocInterposerSwift.so`. Pass `--testing-library swift-testing --no-parallel --filter SSHPerformanceTests`. The ordinary test invocation skips measurement. The cache key above is specific to this reviewed compiler; select the current release cache on another host.

Counters cover the entire process, including both endpoints, SSH crypto, userspace TCP, scheduling and test assertions. Setup measures sixteen fresh authenticated connections with one 4 KiB echo each. Multiplex measures thirty-two new channels on one authenticated connection. Bulk measures four 1 MiB echoes, with upload and download running concurrently. Node creation and host-key generation precede the windows. Five samples retain scheduling variation.

These allocation captures are separate from the matched live OpenSSH timing comparison in `../swift-tailscale/scripts/interop/live.py run ssh`, which runs Swift and the pinned Rust reference over verified direct/DERP paths. Rust-wide allocation totals are not inferred from Swift's interposer counters or process resident memory.
