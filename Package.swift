// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "leansim",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "LeanSimCore", targets: ["LeanSimCore"]),
        .library(name: "LeanSimMCP", targets: ["LeanSimMCP"]),
        .executable(name: "leansim", targets: ["leansim"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.12.1"),
    ],
    targets: [
        .target(name: "LeanSimCore"),
        .target(name: "LeanSimMCP", dependencies: [
            "LeanSimCore", .product(name: "MCP", package: "swift-sdk"),
        ]),
        .executableTarget(name: "leansim", dependencies: [
            "LeanSimCore", "LeanSimMCP",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        .testTarget(name: "LeanSimTests", dependencies: [
            "LeanSimCore", "LeanSimMCP", .product(name: "MCP", package: "swift-sdk"),
        ], resources: [.copy("Fixtures")]),
    ]
)
