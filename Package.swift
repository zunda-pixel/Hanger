// swift-tools-version: 6.4

import PackageDescription

let swiftSettings: [SwiftSetting] = [
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InferIsolatedConformances"),
  .enableUpcomingFeature("ImmutableWeakCaptures"),
  .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
  .defaultIsolation(nil),
  .strictMemorySafety(),
  .treatAllWarnings(as: .error),
]

let package = Package(
  name: "Hanger",
  platforms: [.macOS(.v27)],
  products: [
    .library(name: "HangerCore", targets: ["HangerCore"]),
    .library(name: "HangerClient", targets: ["HangerClient"]),
    .library(name: "HangerUI", targets: ["HangerUI"]),
    .executable(name: "hanger", targets: ["hanger"]),
    .executable(name: "hangerd", targets: ["hangerd"]),
    .executable(name: "hanger-shim", targets: ["hanger-shim"]),
  ],
  dependencies: [
    .package(url: "https://github.com/apple/swift-argument-parser", from: "1.8.2"),
    .package(url: "https://github.com/swiftlang/swift-subprocess", from: "1.0.0"),
    .package(url: "https://github.com/modelcontextprotocol/swift-sdk", from: "1.0.0"),
    .package(url: "https://github.com/apple/swift-certificates", from: "1.23.1"),
    .package(url: "https://github.com/apple/swift-crypto", "4.0.0"..<"6.0.0"),
    .package(url: "https://github.com/apple/swift-asn1", from: "1.5.0"),
    .package(url: "https://github.com/migueldeicaza/SwiftTerm", from: "1.99.6"),
  ],
  targets: [
    .target(name: "HangerCore"),
    .target(name: "HangerClient", dependencies: ["HangerCore"]),
    .target(name: "HangerLauncher", dependencies: ["HangerCore", "HangerClient", "HangerGit"]),
    .target(
      name: "HangerGit",
      dependencies: ["HangerCore", .product(name: "Subprocess", package: "swift-subprocess")]
    ),
    .target(
      name: "HangerDaemon",
      dependencies: [
        "HangerCore", "HangerGit",
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "Subprocess", package: "swift-subprocess"),
        .product(name: "SwiftASN1", package: "swift-asn1"),
        .product(name: "X509", package: "swift-certificates"),
      ]
    ),
    .target(
      name: "HangerMCP",
      dependencies: [
        "HangerCore", "HangerClient",
        .product(name: "MCP", package: "swift-sdk"),
      ]
    ),
    .target(
      name: "HangerUI",
      dependencies: [
        "HangerCore", "HangerClient", "HangerLauncher",
        .product(name: "SwiftTerm", package: "SwiftTerm"),
      ]
    ),
    .executableTarget(
      name: "hanger",
      dependencies: [
        "HangerCore", "HangerClient", "HangerLauncher", "HangerMCP",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ]
    ),
    .executableTarget(
      name: "hangerd",
      dependencies: [
        "HangerCore", "HangerDaemon",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ]
    ),
    .executableTarget(name: "hanger-shim", dependencies: ["HangerCore", "HangerClient"]),
    .testTarget(name: "HangerCoreTests", dependencies: ["HangerCore"]),
    .testTarget(name: "HangerClientTests", dependencies: ["HangerCore", "HangerClient"]),
    .testTarget(
      name: "HangerUITests",
      dependencies: [
        "HangerCore", "HangerClient", "HangerDaemon", "HangerGit", "HangerLauncher", "HangerUI",
        .product(name: "SwiftTerm", package: "SwiftTerm"),
      ]),
    .testTarget(name: "HangerShimTests", dependencies: ["HangerCore", "hanger-shim"]),
    .testTarget(
      name: "HangerCLITests",
      dependencies: [
        "HangerCore", "hanger",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ]
    ),
    .testTarget(
      name: "HangerDaemonTests",
      dependencies: [
        "HangerCore", "HangerClient", "HangerDaemon", "HangerGit", "HangerLauncher", "HangerMCP",
        .product(name: "MCP", package: "swift-sdk"),
        .product(name: "Subprocess", package: "swift-subprocess"),
      ]
    ),
  ],
  swiftLanguageModes: [.v6]
)

for target in package.targets {
  target.swiftSettings = swiftSettings
}
