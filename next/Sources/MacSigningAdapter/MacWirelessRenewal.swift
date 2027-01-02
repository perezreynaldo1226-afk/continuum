#if os(macOS)
import ConnectEngine
import ContainerEngine
import ContinuumCore
import Foundation

public struct MacWirelessRenewalReview: Sendable {
    public let device: DeviceRecord.ID
    let prior: SentinelTrialArtifact
    let candidate: SentinelTrialArtifact
    let baseline: SentinelEvidence
    let reviewedAt: Date
    public var identifier: String { candidate.identifier }
    public var oldProfileExpiry: Date { prior.profileExpiry }
    public var newProfileExpiry: Date { candidate.profileExpiry }
    public var newEffectiveExpiry: Date { candidate.effectiveExpiry }
    public var previousOpens: Int { baseline.opens }
}

public struct MacVerifiedFixtureInstallation: Sendable {
    public let originalIdentifier: String
    public let source: PackageDigest
    public let installation: Installation
}

public struct MacWirelessRenewalEvidence: Sendable {
    public let priorProfileExpiry: Date
    public let profileExpiry: Date
    public let effectiveExpiry: Date
    public let continuity: DataEvidence
    public let verifiedInstallation: MacVerifiedFixtureInstallation
}

extension MacSigningWorkflow {
    /// Controlled fixture renewal: same original source, installed ID, identity, team,
    /// version/build and exact entitlements; only a genuinely newer profile is accepted.
    /// Both the old and new executable/profile fingerprints are compared to Sentinel's
    /// own report, not inferred from an installer exit or app listing.
    public static func reviewWirelessRenewal(signed: MacSignedFixture, review: MacSigningReview,
                                              device: DeviceRecord.ID) async throws -> MacWirelessRenewalReview {
        guard signed.device == device else {
            throw EngineError(.connect, .device, "Sign the fixture for this selected device first.")
        }
        return try await Task.detached(priority: .utility) {
            try withTrialApp(signed: signed, review: review) { app, report in
                let candidate = try trialArtifact(app: app, report: report, signed: signed, review: review)
                let installed = try MacCoreDeviceInventory().requireRenewalTarget(device: device,
                    profileDevices: review.profile.devices, identifier: candidate.identifier)
                guard installed.version == candidate.version, installed.build == candidate.build else {
                    throw EngineError(.renewal, .identity, "The installed app version/build does not match a renewal.")
                }
                let baseline = try SentinelEvidenceReader.read(device: device, identifier: candidate.identifier)
                try WirelessTrialGate.requireCableFree()
                let root = try SentinelTrialJournal.location(device: device, identifier: candidate.identifier)
                let (_, previous) = try SentinelTrialJournal.current(root: root, evidence: baseline)
                guard previous.artifact.permitsRenewal(to: candidate, now: Date()) else {
                    throw EngineError(.renewal, .profile, "Renewal requires the original source, same signing identity and entitlements, and a strictly newer profile.")
                }
                return MacWirelessRenewalReview(device: device, prior: previous.artifact, candidate: candidate,
                                                baseline: baseline, reviewedAt: Date())
            }
        }.value
    }

    /// One explicitly confirmed supervised replacement, using the same Xcode
    /// installer as fresh trials. Cables must remain disconnected to test Wi-Fi.
    /// This is not a production scheduler/transport lock.
    public static func runWirelessRenewal(signed: MacSignedFixture, review: MacSigningReview,
                                          trial: MacWirelessRenewalReview) async throws -> MacDeviceTrialResult {
        guard signed.device == trial.device, Date().timeIntervalSince(trial.reviewedAt) >= 0,
              Date().timeIntervalSince(trial.reviewedAt) <= 120,
              let uuid = UUID(uuidString: trial.device.value) else {
            throw EngineError(.renewal, .needsOwner, "Review this renewal again before dispatch.")
        }
        let status = try await Task.detached(priority: .userInitiated) {
            try withTrialApp(signed: signed, review: review) { app, report in
                let candidate = try trialArtifact(app: app, report: report, signed: signed, review: review)
                guard candidate == trial.candidate else { throw SentinelTrialJournal.failure() }
                let inventory = MacCoreDeviceInventory()
                let installed = try inventory.requireRenewalTarget(device: trial.device,
                     profileDevices: review.profile.devices, identifier: trial.identifier)
                guard installed.version == candidate.version, installed.build == candidate.build else {
                    throw SentinelTrialJournal.failure()
                }
                let baseline = try SentinelEvidenceReader.read(device: trial.device, identifier: trial.identifier)
                guard baseline == trial.baseline else {
                    throw EngineError(.renewal, .needsOwner, "Sentinel's baseline changed after review. Review again.")
                }
                let root = try SentinelTrialJournal.location(device: trial.device, identifier: trial.identifier)
                let (cursor, previous) = try SentinelTrialJournal.current(root: root, evidence: baseline)
                guard previous.artifact == trial.prior, previous.artifact.permitsRenewal(to: candidate, now: Date()) else {
                    throw SentinelTrialJournal.failure()
                }
                try WirelessTrialGate.requireCableFree()
                try SentinelTrialJournal.reserve(cursor.appendingPathComponent("renewal", isDirectory: true),
                    record: SentinelTrialRecord(artifact: candidate, baseline: baseline, recordedAt: Date()))
                try WirelessTrialGate.requireCableFree()
                return dispatchTrial(app: app, uuid: uuid)
            }
        }.value

        // The installer result is not a renewal receipt. Open Sentinel and verify
        // its new evidence separately; a timeout must never be automatically retried.
        let inventory = MacCoreDeviceInventory()
        do {
            let observed = try await inventory.inspectApp(device: trial.device, identifier: trial.identifier)
            _ = try await inventory.matchProfileTarget(device: trial.device, transport: .network, profileDevices: review.profile.devices)
            try WirelessTrialGate.requireCableFree()
            return MacDeviceTrialResult(toolReportedSuccess: status, installedObservation: observed, observedRouteAfter: true)
        } catch {
            return MacDeviceTrialResult(toolReportedSuccess: status, installedObservation: nil, observedRouteAfter: false)
        }
    }

    /// Reconcile from the durable journal even after restarting the Mac host.
    /// The fixture proves its own profile bytes and data token/count; this is
    /// controlled self-report, not a general installed code or certificate-expiry verdict.
    public static func verifyWirelessRenewal(review: MacSigningReview,
                                             device: DeviceRecord.ID) async throws -> MacWirelessRenewalEvidence {
        try await Task.detached(priority: .utility) {
            let identifier = review.part.installedIdentifier
            let installed = try MacCoreDeviceInventory().requireRenewalTarget(device: device,
                profileDevices: review.profile.devices, identifier: identifier)
            let after = try SentinelEvidenceReader.read(device: device, identifier: identifier)
            try WirelessTrialGate.requireCableFree()
            let root = try SentinelTrialJournal.location(device: device, identifier: identifier)
            let (cursor, current) = try SentinelTrialJournal.current(root: root, evidence: after)
            guard current.updateInputs == nil, let before = current.baseline, after.retainsData(from: before),
                  current.artifact.source == review.source, installed.version == after.version,
                  installed.build == after.build, current.artifact.profileSHA256 == review.profileDigest.sha256,
                  current.artifact.identity == review.identity.id, current.artifact.team == review.profile.metadata.team,
                  current.artifact.effectiveExpiry > Date() else {
                throw EngineError(.renewal, .profile, "The renewed Sentinel has not provided matching new-profile and continuity evidence.")
            }
            let old = try SentinelTrialJournal.priorRecord(for: cursor)
            guard current.follows(old) else {
                throw SentinelTrialJournal.failure()
            }
            try WirelessTrialGate.requireCableFree()
            let continuity = DataEvidence(tokenBefore: before.token, countBefore: before.opens,
                                          tokenAfter: after.token, countAfter: after.opens, readAt: Date())
            let verified = verifiedInstallation(review: review, device: device, record: current, evidence: continuity)
            return MacWirelessRenewalEvidence(priorProfileExpiry: old.artifact.profileExpiry,
                profileExpiry: current.artifact.profileExpiry, effectiveExpiry: current.artifact.effectiveExpiry,
                continuity: continuity, verifiedInstallation: verified)
        }.value
    }

    /// Establish the first controlled fixture installation's expiry and baseline
    /// from the pinned local trial artifact and the app's actual report.
    public static func verifyFixtureInstallation(review: MacSigningReview, device: DeviceRecord.ID,
                                                  transport: DeviceRecord.Transport) async throws -> MacVerifiedFixtureInstallation {
        let identifier = review.part.installedIdentifier
        let inventory = MacCoreDeviceInventory()
        _ = try await inventory.matchProfileTarget(device: device, transport: transport, profileDevices: review.profile.devices)
        guard let installed = try await inventory.inspectApp(device: device, identifier: identifier),
              installed.builtByDeveloper == true else { throw SentinelTrialJournal.failure() }
        let result = try await Task.detached(priority: .utility) {
            let observed = try SentinelEvidenceReader.read(device: device, identifier: identifier)
            let root = try SentinelTrialJournal.location(device: device, identifier: identifier)
            let (_, record) = try SentinelTrialJournal.current(root: root, evidence: observed)
            guard record.artifact.source == review.source,
                  record.artifact.identity == review.identity.id, record.artifact.team == review.profile.metadata.team,
                  record.artifact.profileSHA256 == review.profileDigest.sha256,
                  record.artifact.effectiveExpiry > Date(),
                  installed.version == observed.version, installed.build == observed.build else {
                throw SentinelTrialJournal.failure()
            }
            let data = DataEvidence(tokenBefore: record.baseline?.token, countBefore: record.baseline?.opens,
                                    tokenAfter: observed.token, countAfter: observed.opens, readAt: Date())
            return verifiedInstallation(review: review, device: device, record: record, evidence: data)
        }.value
        _ = try await inventory.matchProfileTarget(device: device, transport: transport, profileDevices: review.profile.devices)
        return result
    }

    static func verifiedInstallation(review: MacSigningReview, device: DeviceRecord.ID,
                                              record: SentinelTrialRecord, evidence: DataEvidence) -> MacVerifiedFixtureInstallation {
        MacVerifiedFixtureInstallation(originalIdentifier: review.part.originalIdentifier, source: record.artifact.source,
            installation: Installation(device: device, installedIdentifier: record.artifact.identifier,
                                       team: record.artifact.team, installedAt: record.recordedAt,
                                       expiresAt: record.artifact.effectiveExpiry, data: .nativeContainer, dataEvidence: evidence))
    }
}
#endif
