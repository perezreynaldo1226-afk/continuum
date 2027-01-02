// Continuum Next — ContinuumLifecycle: Host-level bridge joining RenewalEngine,
// LibraryEngine, and AccountEngine for Sentinel's self-update & renewal preparation.
//
// BOUNDARY: Strictly prepares the `InstallPlan` (`.notDispatched` `InstallReceipt`) and
// `AccountProvisioningOutcome` (reusing existing cert/App IDs and fetching profile metadata).
// Never triggers live signing or physical device install dispatch.

import AccountEngine
import ContinuumCore
import Foundation
import LibraryEngine
import RenewalEngine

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
}
