// swift-tools-version: 5.10
import PackageDescription
let package = Package(
    name: "WhaleDock",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "NarwhalCore", resources: [.copy("Plugins")]),
        .executableTarget(name: "WhaleDock", dependencies: ["NarwhalCore"], path: "Sources/NarwhalMenu"),
        .testTarget(name: "NarwhalCoreTests", dependencies: ["NarwhalCore", "WhaleDock"])
    ]
)
