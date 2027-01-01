// swift-tools-version:5.9
// Continuum Next: an independently designed Continuum. ContinuumCore holds the shared contracts every engine and
// both platform hosts use; each engine is its own target behind those contracts.
import PackageDescription

let package = Package(
    name: "ContinuumNext",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "ContinuumCore", targets: ["ContinuumCore"]),
        .library(name: "ContainerEngine", targets: ["ContainerEngine"]),
        .library(name: "SigningEngine", targets: ["SigningEngine"]),
    ],
    targets: [
        .target(name: "ContinuumCore"),
        .target(name: "ContainerEngine", dependencies: ["ContinuumCore"]),
        .target(name: "SigningEngine", dependencies: ["ContinuumCore", "ContainerEngine"]),
        .testTarget(name: "ContinuumCoreTests", dependencies: ["ContinuumCore"]),
        .testTarget(name: "ContainerEngineTests", dependencies: ["ContainerEngine"]),
        .testTarget(name: "SigningEngineTests", dependencies: ["SigningEngine"]),
    ]
)
