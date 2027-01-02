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
        .library(name: "ConnectEngine", targets: ["ConnectEngine"]),
        .library(name: "RenewalEngine", targets: ["RenewalEngine"]),
        .library(name: "LibraryEngine", targets: ["LibraryEngine"]),
        .library(name: "LibraryUI", targets: ["LibraryUI"]),
        .library(name: "AccountEngine", targets: ["AccountEngine"]),
        .library(name: "AccountUI", targets: ["AccountUI"]),
        .library(name: "AppleSignIn", targets: ["AppleSignIn"]),
        .executable(name: "ContinuumNextMac", targets: ["ContinuumNextMac"]),
    ],
    targets: [
        .target(name: "ContinuumCore"),
        // Portable package, signature and profile readers, shared by every engine and both hosts.
        .target(name: "ContinuumPackage"),
        .target(name: "ContainerEngine", dependencies: ["ContinuumCore", "ContinuumPackage"]),
        .target(name: "SigningEngine", dependencies: ["ContinuumCore", "ContinuumPackage", "ContainerEngine"]),
        // App data: backup, restore and encrypted export, from our phase 4 work.
        .target(name: "DataEngine"),
        .target(name: "ConnectEngine", dependencies: ["ContinuumCore"]),
        .target(name: "RenewalEngine", dependencies: ["ContinuumCore"]),
        .target(name: "LibraryEngine", dependencies: ["ContinuumCore"]),
        .target(name: "LibraryUI", dependencies: ["LibraryEngine", "ContinuumCore"]),
        .target(name: "AccountEngine", dependencies: ["ContinuumCore"]),
        .target(name: "AccountUI", dependencies: ["AccountEngine", "ContinuumCore"]),
        .target(name: "AppleSignIn", dependencies: ["AccountEngine", "ContinuumCore"]),
        .testTarget(name: "AccountEngineTests", dependencies: ["AccountEngine", "ContinuumCore"]),
        .testTarget(name: "AccountUITests", dependencies: ["AccountUI", "AccountEngine", "ContinuumCore"]),
        .testTarget(name: "AppleSignInTests", dependencies: ["AppleSignIn", "AccountEngine", "ContinuumCore"]),
        .target(name: "MacUpdateLab", dependencies: ["ContainerEngine", "ContinuumCore", "LibraryEngine", "RenewalEngine", "SigningEngine"]),
        .target(name: "MacSigningAdapter", dependencies: ["ContinuumCore", "ContainerEngine", "SigningEngine", "ConnectEngine", "AccountEngine", "AppleSignIn", "LibraryEngine", "RenewalEngine"]),
        .executableTarget(name: "ContinuumNextMac", dependencies: ["ContinuumCore", "ContainerEngine", "SigningEngine", "ConnectEngine", "RenewalEngine", "MacSigningAdapter", "LibraryEngine", "LibraryUI", "MacUpdateLab", "AccountEngine", "AccountUI", "AppleSignIn"]),
        .testTarget(name: "MacUpdateLabTests", dependencies: ["MacUpdateLab", "ContinuumCore"]),
        .testTarget(name: "MacSigningAdapterTests", dependencies: ["ContinuumCore", "SigningEngine", "MacSigningAdapter", "AccountEngine", "AppleSignIn", "LibraryEngine", "RenewalEngine"]),
        .testTarget(name: "ConnectEngineTests", dependencies: ["ConnectEngine", "ContinuumCore"]),
        .testTarget(name: "RenewalEngineTests", dependencies: ["RenewalEngine", "ContinuumCore"]),
        .testTarget(name: "LibraryEngineTests", dependencies: ["LibraryEngine", "ContinuumCore"]),
        .testTarget(name: "LibraryUITests", dependencies: ["LibraryUI", "LibraryEngine", "ContinuumCore"]),
        // Its original contract tests, as a program: the crash tests run it again as a child and kill it.
        .executableTarget(name: "DataContractTests", dependencies: ["DataEngine"]),
        .testTarget(name: "DataEngineTests", dependencies: ["DataContractTests"]),
        .testTarget(name: "ContinuumPackageTests", dependencies: ["ContinuumPackage"]),
        .testTarget(name: "ContinuumCoreTests", dependencies: ["ContinuumCore"]),
        .testTarget(name: "ContainerEngineTests", dependencies: ["ContainerEngine", "ContinuumPackage"]),
        .testTarget(name: "SigningEngineTests", dependencies: ["SigningEngine", "ContinuumPackage"]),
    ]
)
