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

// Sibling swift-tailscale packages resolve from GitHub. The monorepo sets
// TAILSCALE_LOCAL_DEPS to build their working copies instead.
extension Package.Dependency {
	static func sibling(_ name: String) -> Package.Dependency {
		Context.environment["TAILSCALE_LOCAL_DEPS"] == nil
			? .package(url: "https://github.com/hiimtmac/\(name).git", branch: "main")
			: .package(path: "../\(name)")
	}
}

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
		.sibling("swift-tailscale"),
		.package(url: "https://github.com/apple/swift-docc-plugin.git", from: "1.4.3"),
		.package(url: "https://github.com/apple/swift-collections.git", from: "1.7.5"),
		.package(url: "https://github.com/apple/swift-crypto.git", from: "5.1.2"),
		.package(url: "https://github.com/apple/swift-log.git", from: "1.14.0"),
		.package(url: "https://github.com/apple/swift-nio.git", from: "2.106.0"),
		.package(url: "https://github.com/hiimtmac/swift-nio-ssh.git", revision: "3b88313967cc8ee318a510547c863ae5feaa3025"),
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

// Local dependency paths in the exact copied manifest are relative to its owner.
// Rebase only filesystem dependencies for this nested development package.
package.dependencies = package.dependencies.map { dependency in
	switch dependency.kind {
	case .fileSystem(let name, let path):
		if let name { return .package(name: name, path: "../" + path) }
		return .package(path: "../" + path)
	default: return dependency
	}
}
package.dependencies += [.package(url: "https://github.com/ordo-one/benchmark.git", exact: "1.39.1")]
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
