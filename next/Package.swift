// swift-tools-version:5.9
// Continuum Next: an independently designed Continuum. ContinuumCore holds the shared contracts every engine and
// both platform hosts use; each engine is its own target behind those contracts.
import PackageDescription

let package = Package(
    name: "ContinuumNext",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "ContinuumCore", targets: ["ContinuumCore"]),
        .library(name: "ContinuumPackage", targets: ["ContinuumPackage"]),
        .library(name: "ContainerEngine", targets: ["ContainerEngine"]),
        .library(name: "SigningEngine", targets: ["SigningEngine"]),
        .library(name: "DataEngine", targets: ["DataEngine"]),
        .library(name: "AccountEngine", targets: ["AccountEngine"]),
    ],
    targets: [
        .target(name: "ContinuumCore"),
        // Portable package, signature and profile readers, shared by every engine and both hosts.
        .target(name: "ContinuumPackage"),
        .target(name: "ContainerEngine", dependencies: ["ContinuumCore", "ContinuumPackage"]),
        .target(name: "SigningEngine", dependencies: ["ContinuumCore", "ContinuumPackage", "ContainerEngine"]),
        // App data: backup, restore and encrypted export, from our phase 4 work.
        .target(name: "DataEngine"),
        .target(name: "AccountEngine", dependencies: ["ContinuumCore"]),
        // Its original contract tests, as a program: the crash tests run it again as a child and kill it.
        .executableTarget(name: "DataContractTests", dependencies: ["DataEngine"]),
        .testTarget(name: "DataEngineTests", dependencies: ["DataContractTests"]),
        .testTarget(name: "ContinuumPackageTests", dependencies: ["ContinuumPackage"]),
        .testTarget(name: "ContinuumCoreTests", dependencies: ["ContinuumCore"]),
        .testTarget(name: "ContainerEngineTests", dependencies: ["ContainerEngine", "ContinuumPackage"]),
        .testTarget(name: "SigningEngineTests", dependencies: ["SigningEngine", "ContinuumPackage"]),
        .testTarget(name: "AccountEngineTests", dependencies: ["AccountEngine", "ContinuumCore"]),
    ]
)
