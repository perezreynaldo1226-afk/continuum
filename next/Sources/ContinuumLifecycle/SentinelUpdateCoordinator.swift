// Continuum Next — ContinuumLifecycle: Host-level bridge joining RenewalEngine,
// LibraryEngine, and AccountEngine for Sentinel's self-update & renewal preparation.
//
// BOUNDARY: Strictly prepares the `InstallPlan` (`.notDispatched` `InstallReceipt`) and
// `AccountProvisioningOutcome` (reusing existing cert/App IDs and fetching profile metadata).
// Never triggers live signing or physical device install dispatch.

import AccountEngine
import ConnectEngine
import ContinuumCore
import CryptoKit
import Foundation
import LibraryEngine
import RenewalEngine

public protocol BundleSigningAdapter: Sendable {
    func sign(
        plan: InstallPlan,
        sourcePackage: URL,
        identity: SigningIdentityRef,
        profilesByPath: [String: ProfileMetadata]
    ) async throws -> URL
}

public struct ExecutedSelfUpdate: Equatable, Sendable {
    public let receipt: InstallReceipt
    public let recordedInstallation: Bool

    public init(receipt: InstallReceipt, recordedInstallation: Bool) {
        self.receipt = receipt
        self.recordedInstallation = recordedInstallation
    }
}

public struct PreparedSelfUpdate: Equatable, Sendable {
    public let handoff: PreparedInstallHandoff
    public let provisioning: AccountProvisioningOutcome

    public init(handoff: PreparedInstallHandoff, provisioning: AccountProvisioningOutcome) {
        self.handoff = handoff
        self.provisioning = provisioning
    }
}

public struct SentinelUpdateCoordinator: Sendable {
    private let planner: SignedUpdatePlanner
    private let provisioningFlow: AccountProvisioningFlow

    public init(planner: SignedUpdatePlanner, provisioningFlow: AccountProvisioningFlow) {
        self.planner = planner
        self.provisioningFlow = provisioningFlow
    }

    /// Bridges a verified release candidate (`RenewalEngine`) into `LibraryEngine.SignedUpdatePlanner`
    /// and `AccountEngine.AccountProvisioningFlow.prepareRenewal`, preserving per-device renamed
    /// bundle identifiers and returning `.notDispatched` until signing & Connect dispatch run.
    public func prepareSelfUpdate(
        candidate: VerifiedUpdateCandidate,
        device: DeviceRecord.ID,
        team: String,
        session: AccountSessionRef,
        existingIdentity: SigningIdentityRef? = nil,
        preferredMode: ExecutionMode? = nil,
        transport: DeviceRecord.Transport? = nil,
        appIDConsent: AccountMutationConsent? = nil,
        profileConsent: AccountMutationConsent,
        at now: Date = Date()
    ) async throws -> PreparedSelfUpdate {
        let package = SignedUpdatePackage(
            channel: candidate.release.manifest.channel,
            sequence: candidate.release.manifest.sequence,
            expectedBundleIdentifier: candidate.release.manifest.appIdentifier,
            expectedDigest: candidate.artifact,
            stagedArtifactURL: candidate.stagedArtifactURL,
            authenticatedNotes: candidate.release.manifest.notes
        )
        let handoff = try await planner.prepareInstallPlan(
            for: package,
            device: device,
            team: team,
            identity: existingIdentity,
            preferredMode: preferredMode,
            transport: transport,
            at: now
        )
        let provisioning: AccountProvisioningOutcome
        if let existingInstallation = handoff.entry.record.installations.first(where: { $0.device == device }) {
            provisioning = try await provisioningFlow.prepareRenewal(
                session: session,
                team: team,
                report: handoff.report,
                existingInstallation: existingInstallation,
                plannedParts: handoff.plan.parts,
                appIDConsent: appIDConsent,
                profileConsent: profileConsent,
                at: now
            )
        } else {
            provisioning = try await provisioningFlow.prepareProvisioning(
                session: session,
                team: team,
                report: handoff.report,
                plannedParts: handoff.plan.parts,
                devices: [device],
                isReplacement: handoff.plan.replacesExisting,
                appIDConsent: appIDConsent,
                profileConsent: profileConsent,
                at: now
            )
        }
        return PreparedSelfUpdate(handoff: handoff, provisioning: provisioning)
    }

    /// Executes a prepared & provisioned self-update through `BundleSigningAdapter` -> `ConnectEngineAPI.install`,
    /// reconciles `RenewalEngine`, and records the installation in `AppCatalogStore` ONLY on authoritative `.confirmed`.
    public func executePreparedUpdate(
        _ prepared: PreparedSelfUpdate,
        sourcePackage: URL,
        jobID: UUID,
        currentInstallation: Installation?,
        team: String,
        signer: any BundleSigningAdapter,
        connector: any ConnectEngineAPI,
        renewalEngine: RenewalEngine,
        catalog: AppCatalogStore,
        dataEngine: (any DataEngineAPI)? = nil,
        dataEvidence: DataEvidence? = nil,
        at now: Date = Date()
    ) async throws -> ExecutedSelfUpdate {
        guard case .ready(let identity, let profilesByPath, _) = prepared.provisioning else {
            throw AccountError.wrongStep
        }

        let sourceData = try Data(contentsOf: sourcePackage)
        let sourceHex = SHA256.hash(data: sourceData).map { String(format: "%02x", $0) }.joined()
        let sourceDigest = PackageDigest(size: sourceData.count, sha256: sourceHex)
        guard sourceDigest == prepared.handoff.plan.source else {
            throw EngineError(.container, .invalidPackage, "Source package fingerprint does not match the prepared install plan.")
        }

        if let currentInstallation, let dataEngine {
            try await dataEngine.prepareBackup(for: currentInstallation, at: now)
        }

        let basePlan = prepared.handoff.plan
        guard identity.team == team else {
            throw EngineError(.signing, .identity, "Signing identity team \(identity.team) does not match \(team).")
        }
        guard Set(profilesByPath.keys) == Set(basePlan.parts.map(\.path)) else {
            throw EngineError(.signing, .profile, "Provisioning profiles must match the exact planned non-framework paths.")
        }

        let signedParts = try basePlan.parts.map { part in
            guard let profile = profilesByPath[part.path] else {
                throw EngineError(.signing, .profile, "Missing provisioning profile for \(part.installedIdentifier).")
            }
            let expectedAppID = "\(team).\(part.installedIdentifier)"
            guard profile.team == team, profile.applicationIdentifier == expectedAppID else {
                throw EngineError(.signing, .profile, "Provisioning profile App ID \(profile.applicationIdentifier) does not match \(expectedAppID).")
            }
            return PlannedPart(
                path: part.path,
                originalIdentifier: part.originalIdentifier,
                installedIdentifier: part.installedIdentifier,
                profile: profile
            )
        }
        let signedURL = try await signer.sign(
            plan: basePlan,
            sourcePackage: sourcePackage,
            identity: identity,
            profilesByPath: profilesByPath
        )
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: signedURL.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw EngineError(.signing, .unsupported, "Signed IPA archive is required before install dispatch.")
        }
        let signedData = try Data(contentsOf: signedURL)
        let signedHex = SHA256.hash(data: signedData).map { String(format: "%02x", $0) }.joined()
        let signedDigest = PackageDigest(size: signedData.count, sha256: signedHex)

        let signedPlan = InstallPlan(
            id: basePlan.id,
            app: basePlan.app,
            source: basePlan.source,
            device: basePlan.device,
            mode: basePlan.mode,
            identity: identity,
            parts: signedParts,
            replacesExisting: basePlan.replacesExisting,
            transport: basePlan.transport,
            signedPackage: signedDigest
        )

        let isLaterExpiryRenewal = currentInstallation.flatMap { existing in
            existing.expiresAt.map { prior in
                signedParts.allSatisfy { ($0.profile?.expiresAt ?? .distantPast) > prior }
            }
        } ?? false

        if let currentInstallation, isLaterExpiryRenewal {
            try await renewalEngine.begin(job: jobID, plan: signedPlan, current: currentInstallation, now: now)
        }
        let receipt = try await connector.install(signedPlan, signedPackage: signedURL)

        let resolvedEvidence: DataEvidence?
        if receipt.outcome == .confirmed, let currentInstallation, let dataEngine {
            resolvedEvidence = try await dataEngine.verifyContinuity(for: currentInstallation, after: receipt, at: receipt.completedAt)
        } else if receipt.outcome == .confirmed, currentInstallation != nil {
            resolvedEvidence = dataEvidence
        } else {
            resolvedEvidence = nil
        }

        if currentInstallation != nil, isLaterExpiryRenewal {
            try await renewalEngine.reconcile(job: jobID, receipt: receipt, evidence: resolvedEvidence)
        }

        var recorded = false
        if receipt.outcome == .confirmed {
            guard receipt.plan == signedPlan.id,
                  receipt.sent == signedDigest,
                  receipt.readBack.count == signedPlan.parts.count,
                  Set(receipt.readBack) == Set(signedPlan.parts.map(\.installedIdentifier)) else {
                throw EngineError(.connect, .invalidPackage, "Install receipt does not match the signed plan or installed identifiers.")
            }
            if let hostPart = signedPlan.parts.first(where: { $0.path.isEmpty }) ?? signedPlan.parts.first {
                let dataLocation: Installation.DataLocation = (signedPlan.mode == .native)
                    ? .nativeContainer
                    : .hosted(folder: prepared.handoff.entry.record.bundleIdentifier)
                let installation = Installation(
                    device: signedPlan.device,
                    installedIdentifier: hostPart.installedIdentifier,
                    team: team,
                    installedAt: receipt.completedAt,
                    expiresAt: receipt.profileExpiry,
                    data: dataLocation,
                    dataEvidence: resolvedEvidence
                )
                try await catalog.recordInstallation(
                    installation,
                    for: prepared.handoff.entry.id,
                    at: receipt.completedAt,
                    expectedSource: signedPlan.source
                )
                recorded = true
            }
        }
        return ExecutedSelfUpdate(receipt: receipt, recordedInstallation: recorded)
    }
}
