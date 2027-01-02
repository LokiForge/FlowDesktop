// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "VeyKite",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "LocalHTTP", linkerSettings: [.linkedLibrary("curl")]),
        .target(name: "FlowKit", dependencies: ["LocalHTTP"]),
        .target(name: "FlowControl", dependencies: ["FlowKit"]),
        .executableTarget(name: "VeyKiteHost", dependencies: ["FlowKit"], path: "Sources/Flow"),
        .executableTarget(name: "FlowImport", dependencies: ["FlowKit"]),
        .executableTarget(name: "FlowService", dependencies: ["FlowKit"]),
        .testTarget(name: "VeyKiteHostTests", dependencies: ["VeyKiteHost"]),
        .testTarget(name: "FlowKitTests", dependencies: ["FlowKit", "FlowControl"])
    ]
)
