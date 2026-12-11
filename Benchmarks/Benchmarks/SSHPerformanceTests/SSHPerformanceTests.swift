// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Benchmark
import MallocInterposerSwift
import NIOCore
import NIOSSH
import PlatformFoundation
import TailscaleSSH
import Testing

@Suite("SSH allocation controls", .serialized, .timeLimit(.minutes(3)))
struct SSHPerformanceTests {
	@Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFT_TAILSCALE_SSH_ALLOCATIONS"] == "1"))
	func workloads() async throws(any Error) {
		MallocInterposerSwift.initialize()
		MallocInterposerSwift.hook()
		let control = Array(repeating: UInt8(17), count: 65_536)
		blackHole(control)
		MallocInterposerSwift.unhook()
		let positive = MallocInterposerSwift.getStatistics()
		#expect(positive.mallocCount > 0 && positive.mallocBytesCount >= 65_536)
		print("SSH_CONTROL count=\(positive.mallocCount) bytes=\(positive.mallocBytesCount)")
		try await SSHFixture.withServer(makeHandler: { _ in EchoHandler() }) { node, endpoint, loop, host in
			for sample in 0..<5 {
				try await measure(name: "setup", sample: sample, operations: 16, bytes: 4096) {
					for _ in 0..<16 {
						try await SSHTestClient.withConnection(
							node: node,
							endpoint: endpoint,
							loop: loop,
							hostKey: host
						) { client in
							try await exchange(client: client, bytes: 4096)
						}
					}
				}
				try await SSHTestClient.withConnection(node: node, endpoint: endpoint, loop: loop, hostKey: host) {
					client in
					// Authentication and one warm channel precede both windows.
					try await exchange(client: client, bytes: 4096)
					try await measure(name: "multiplex", sample: sample, operations: 32, bytes: 4096) {
						for _ in 0..<32 { try await exchange(client: client, bytes: 4096) }
					}
					try await measure(name: "bulk", sample: sample, operations: 4, bytes: 1_048_576) {
						for _ in 0..<4 { try await exchange(client: client, bytes: 1_048_576) }
					}
				}
			}
		}
	}

	private func measure(
		name: String,
		sample: Int,
		operations: Int,
		bytes: Int,
		body: () async throws(any Error) -> Void
	) async throws(any Error) {
		let clock = ContinuousClock()
		MallocInterposerSwift.initialize()
		MallocInterposerSwift.hook()
		let start = clock.now
		do {
			try await body()
		} catch {
			MallocInterposerSwift.unhook()
			throw error
		}
		let duration = start.duration(to: clock.now)
		MallocInterposerSwift.unhook()
		let stats = MallocInterposerSwift.getStatistics()
		let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
		print(
			"SSH_MEASURE workload=\(name) sample=\(sample) operations=\(operations) bytes=\(bytes) seconds=\(seconds) count=\(stats.mallocCount) allocated=\(stats.mallocBytesCount)"
		)
	}

	private func exchange(
		client: SSHTestClient,
		bytes: Int
	) async throws(any Error) {
		try await client.withSession { channel, input in
			async let sending: Void = upload(channel: channel, bytes: bytes)
			var received = 0
			for try await data in input {
				guard case .byteBuffer(let buffer) = data.data else { throw TestFailure.application }
				guard buffer.readableBytesView.allSatisfy({ $0 == 73 }) else { throw TestFailure.application }
				received += buffer.readableBytes
			}
			try await sending
			#expect(received == bytes)
		}
	}

	private func upload(
		channel: any Channel,
		bytes: Int
	) async throws(any Error) {
		var remaining = bytes
		let payload = ByteBuffer(repeating: 73, count: 16_384)
		while remaining > 0 {
			let size = min(remaining, payload.readableBytes)
			let buffer = payload.getSlice(at: 0, length: size)!
			try await channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer))).get()
			remaining -= size
		}
		try await channel.close(mode: .output).get()
	}
}
