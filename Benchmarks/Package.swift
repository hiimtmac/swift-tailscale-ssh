// swift-tools-version: 6.4
// MARK: - BEGIN exact copy of the adapter Package.swift (scripts/checks/check-package-copies.py)
// swift-format-ignore-file

import PackageDescription

// Platforms whose Swift runtime ships with the OS. Their package floor is 26, so
// Apple 27 standard-library APIs come from the Compatibility substitutes.
let applePlatforms: [Platform] = [.macOS, .macCatalyst, .iOS, .tvOS, .watchOS, .visionOS]

// APPLE_26_SUBSTITUTES selects Apple 26-compatible spellings where native Swift 6.4
// code needs Apple 27; other platforms compile the native code unchanged.
let languageSettings: [SwiftSetting] = [
	.strictMemorySafety(),
	.enableExperimentalFeature("Lifetimes"),
	.enableUpcomingFeature("ExistentialAny"),
	.enableUpcomingFeature("InternalImportsByDefault"),
	.enableUpcomingFeature("MemberImportVisibility"),
	.enableUpcomingFeature("ImmutableWeakCaptures"),
	.enableUpcomingFeature("NonisolatedNonsendingByDefault"),
	.enableUpcomingFeature("InferIsolatedConformances"),
	.define("APPLE_26_SUBSTITUTES", .when(platforms: applePlatforms)),
]

let package = Package(
	name: "swift-tailscale-ssh",
	platforms: [
		.macOS(.v26),
		.iOS(.v26),
		.tvOS(.v26),
		.watchOS(.v26),
		.visionOS(.v26),
	],
	products: [
		.library(name: "TailscaleSSH", targets: ["TailscaleSSH"])
	],
	dependencies: [
		.package(url: "https://github.com/hiimtmac/swift-tailscale.git", .upToNextMinor(from: "0.1.0")),
		.package(url: "https://github.com/apple/swift-docc-plugin.git", from: "1.4.3"),
		.package(url: "https://github.com/apple/swift-collections.git", from: "1.7.5"),
		.package(url: "https://github.com/apple/swift-crypto.git", from: "5.1.2"),
		.package(url: "https://github.com/apple/swift-log.git", from: "1.14.0"),
		.package(url: "https://github.com/apple/swift-nio.git", from: "2.106.0"),
		.package(url: "https://github.com/hiimtmac/swift-nio-ssh.git", revision: "b5ec5b2a4de9293e4076c0df8c6d026d15508ed3"),
		.package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.37.6"),
	],
	targets: [
		.target(
			name: "TailscaleSSH",
			dependencies: [
				.product(name: "DequeModule", package: "swift-collections"),
				.product(name: "Logging", package: "swift-log"),
				.product(name: "NIOCore", package: "swift-nio"),
				.product(name: "NIOSSH", package: "swift-nio-ssh"),
				.product(name: "Tailscale", package: "swift-tailscale"),
				.product(name: "TailscaleNIO", package: "swift-tailscale"),
			],
			swiftSettings: languageSettings
		),
		.testTarget(
			name: "TailscaleSSHTests",
			dependencies: [
				.target(name: "TailscaleSSH"),
				.product(name: "Crypto", package: "swift-crypto"),
				.product(name: "NIOEmbedded", package: "swift-nio"),
				.product(name: "NIOPosix", package: "swift-nio"),
				.product(name: "PlatformFoundation", package: "swift-tailscale"),
				.product(name: "Tailscale", package: "swift-tailscale"),
				.product(name: "TailscaleNIO", package: "swift-tailscale"),
				.product(name: "_TailscaleTestSupport", package: "swift-tailscale"),
				.product(name: "Logging", package: "swift-log"),
				.product(name: "NIOCore", package: "swift-nio"),
				.product(name: "NIOSSH", package: "swift-nio-ssh"),
				.product(name: "NIOSSL", package: "swift-nio-ssl"),
			],
			swiftSettings: languageSettings
		),
	],
	swiftLanguageModes: [.v6]
)
// MARK: - END exact copy of the adapter Package.swift

package.name += "-benchmarks"

package.dependencies += [.package(url: "https://github.com/ordo-one/benchmark.git", exact: "1.44.0")]
package.targets += [
	.testTarget(
		name: "SSHPerformanceTests",
		dependencies: [
			.product(name: "PlatformFoundation", package: "swift-tailscale"),
			.product(name: "_TailscaleTestSupport", package: "swift-tailscale"),
			.product(name: "Tailscale", package: "swift-tailscale"),
			.product(name: "TailscaleNIO", package: "swift-tailscale"),
			.target(name: "TailscaleSSH"),
			.product(name: "NIOSSH", package: "swift-nio-ssh"),
			.product(name: "NIOCore", package: "swift-nio"),
			.product(name: "NIOPosix", package: "swift-nio"),
			.product(name: "Crypto", package: "swift-crypto"),
			.product(name: "Benchmark", package: "benchmark"),
		],
		path: "Benchmarks/SSHPerformanceTests",
		swiftSettings: languageSettings
	)
]

// Local development only: build these packages from neighboring checkouts.
if Context.environment["TAILSCALE_LOCAL_DEPS"] != nil {
	let localPaths = [
		"https://github.com/hiimtmac/swift-tailscale.git": "../../swift-tailscale",
	]
	package.dependencies = package.dependencies.map { dependency in
		guard case .sourceControl(_, let url, _) = dependency.kind, let path = localPaths[url] else {
			return dependency
		}
		return .package(path: path)
	}
}
