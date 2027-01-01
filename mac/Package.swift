// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ContinuumMac",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "ContinuumMac", targets: ["ContinuumMac"])],
    targets: [
        .target(name: "ContinuumMacCore"),
        .executableTarget(name: "ContinuumMac", dependencies: ["ContinuumMacCore"]),
        .testTarget(name: "ContinuumMacCoreTests", dependencies: ["ContinuumMacCore"])
    ]
)
