// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftMCPRouter",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "SwiftMCP", targets: ["SwiftMCP"]),
        .library(name: "SwiftMCPStore", targets: ["SwiftMCPStore"]),
        .library(name: "SwiftMCPOps", targets: ["SwiftMCPOps"]),
        .executable(name: "swift-mcp-router", targets: ["SwiftMCPRouterExecutable"])
    ],
    dependencies: [],
    targets: [
        .target(
            name: "SwiftMCP",
            dependencies: [],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .target(
            name: "SwiftMCPStore",
            dependencies: ["SwiftMCP"],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .target(
            name: "SwiftMCPOps",
            dependencies: ["SwiftMCP", "SwiftMCPStore"],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .executableTarget(
            name: "SwiftMCPRouterExecutable",
            dependencies: ["SwiftMCP", "SwiftMCPStore", "SwiftMCPOps"],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .testTarget(
            name: "SwiftMCPTests",
            dependencies: ["SwiftMCP", "SwiftMCPStore", "SwiftMCPOps"]
        ),
        .testTarget(
            name: "SwiftMCPStoreTests",
            dependencies: ["SwiftMCPStore"]
        ),
        .testTarget(
            name: "SwiftMCPOpsTests",
            dependencies: ["SwiftMCPOps", "SwiftMCPStore", "SwiftMCP"]
        )
    ]
)
