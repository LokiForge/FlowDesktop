// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Flow",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "LocalHTTP", linkerSettings: [.linkedLibrary("curl")]),
        .target(name: "FlowKit", dependencies: ["LocalHTTP"]),
        .target(name: "FlowControl", dependencies: ["FlowKit"]),
        .executableTarget(name: "FlowHost", dependencies: ["FlowKit"], path: "Sources/Flow"),
        .executableTarget(name: "FlowImport", dependencies: ["FlowKit"]),
        .executableTarget(name: "FlowService", dependencies: ["FlowKit"]),
        .testTarget(name: "FlowKitTests", dependencies: ["FlowKit", "FlowControl"])
    ]
)
