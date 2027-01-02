// Continuum Next — ContinuumLifecycle: `BundleSigningAdapter` backed by `ContainerEngine` + `SigningEngine`.

import ContainerEngine
import ContinuumCore
import ContinuumPackage
import Foundation
import SigningEngine

public struct SigningEngineBundleAdapter: BundleSigningAdapter {
    private let container: ContainerEngine
    private let signing: SigningEngine
    private let workingDirectory: URL
    private let keyProvider: @Sendable (SigningIdentityRef) throws -> BundleSigner.Key
    private let profileProvider: @Sendable (ProfileMetadata) throws -> Profile

    public init(
        container: ContainerEngine = ContainerEngine(),
        signing: SigningEngine = SigningEngine(),
        workingDirectory: URL,
        keyProvider: @escaping @Sendable (SigningIdentityRef) throws -> BundleSigner.Key,
        profileProvider: @escaping @Sendable (ProfileMetadata) throws -> Profile
    ) {
        self.container = container
        self.signing = signing
        self.workingDirectory = workingDirectory
        self.keyProvider = keyProvider
        self.profileProvider = profileProvider
    }

    public func sign(
        plan: InstallPlan,
        sourcePackage: URL,
        identity: SigningIdentityRef,
        profilesByPath: [String: ProfileMetadata]
    ) async throws -> URL {
        let report = try container.inspect(sourcePackage)
        guard report.digest == plan.source else {
            throw EngineError(.container, .invalidPackage, "Source package fingerprint changed before signing.")
        }
        guard Set(profilesByPath.keys) == Set(plan.parts.map(\.path)) else {
            throw EngineError(.signing, .profile, "Provisioning profiles must match the exact planned non-framework paths.")
        }
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        let unpackDir = workingDirectory.appendingPathComponent("unpack-\(plan.id.uuidString)", isDirectory: true)
        let unpackedApp = try container.unpack(sourcePackage, report: report, into: unpackDir)
        let prepared = try signing.prepare(app: unpackedApp, report: report, plan: plan.parts)
        let key = try keyProvider(identity)

        var profiles: [String: Profile] = [:]
        for part in plan.parts {
            guard let metadata = profilesByPath[part.path] else {
                #if os(macOS)
                try? FileManager.default.removeItem(at: unpackDir)
                #endif
                throw EngineError(.signing, .profile, "Missing provisioning profile metadata for \(part.installedIdentifier).")
            }
            profiles[part.installedIdentifier] = try profileProvider(metadata)
        }

        let signedParts = try signing.sign(
            prepared,
            report: report,
            key: key,
            profiles: profiles,
            device: plan.device.value
        )

        #if os(macOS)
        defer { try? FileManager.default.removeItem(at: unpackDir) }
        let outputURL = workingDirectory.appendingPathComponent("\(plan.id.uuidString)-signed.ipa")
        let packed = try signing.pack(prepared, parts: signedParts, into: outputURL)
        return packed.package
        #else
        _ = signedParts
        return prepared.app
        #endif
    }
}
