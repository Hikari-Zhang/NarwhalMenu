// swift-tools-version: 5.10
import PackageDescription
let package = Package(
    name: "NarwhalMenu",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "NarwhalCore"),
        .executableTarget(name: "NarwhalMenu", dependencies: ["NarwhalCore"]),
        .testTarget(name: "NarwhalCoreTests", dependencies: ["NarwhalCore", "NarwhalMenu"])
    ]
)
