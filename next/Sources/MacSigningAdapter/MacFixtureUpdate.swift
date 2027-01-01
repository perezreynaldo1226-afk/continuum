#if os(macOS)
import ConnectEngine
import ContinuumCore
import Foundation

public struct MacFixtureUpdateReview: Sendable {
    public let device: DeviceRecord.ID
    public let transport: DeviceRecord.Transport
    public let inputs: MacFixtureUpdateInputs
    let prior: SentinelTrialArtifact
    let candidate: SentinelTrialArtifact
    let baseline: SentinelEvidence
    let reviewedAt: Date
    public var identifier: String { candidate.identifier }
    public var previousOpens: Int { baseline.opens }
    public var profileExpiry: Date { candidate.profileExpiry }
}

extension MacSigningWorkflow {
    /// Only the disposable local 1.0 -> 1.1 fixture rehearsal. The lab keys
    /// authenticate a synthetic feed, not a real publisher or production update.
    public static func reviewFixtureUpdate(signed: MacSignedFixture, review: MacSigningReview,
                                            device: DeviceRecord.ID, transport: DeviceRecord.Transport,
                                            inputs: MacFixtureUpdateInputs) async throws -> MacFixtureUpdateReview {
        guard signed.device == device, signed.source == inputs.candidate else {
            throw SentinelTrialJournal.failure()
        }
        return try await Task.detached(priority: .utility) {
            try withTrialApp(signed: signed, review: review) { app, report in
                let candidate = try trialArtifact(app: app, report: report, signed: signed, review: review)
                let installed = try MacCoreDeviceInventory().requireReplacementTarget(device: device,
                    transport: transport, profileDevices: review.profile.devices, identifier: candidate.identifier)
                let baseline = try SentinelEvidenceReader.read(device: device, identifier: candidate.identifier)
                let root = try SentinelTrialJournal.location(device: device, identifier: candidate.identifier)
                let (_, previous) = try SentinelTrialJournal.current(root: root, evidence: baseline)
                guard installed.version == baseline.version, installed.build == baseline.build,
                      previous.artifact.permitsUpdate(to: candidate, inputs: inputs, now: Date()) else {
                    throw EngineError(.renewal, .identity, "Update requires the verified 1.0/1.1 fixture digests, same installed ID, certificate, profile and entitlements.")
                }
                if transport == .network { try WirelessTrialGate.requireCableFree() }
                return MacFixtureUpdateReview(device: device, transport: transport, inputs: inputs,
                    prior: previous.artifact, candidate: candidate, baseline: baseline, reviewedAt: Date())
            }
        }.value
    }

    public static func runFixtureUpdate(signed: MacSignedFixture, review: MacSigningReview,
                                         trial: MacFixtureUpdateReview) async throws -> MacDeviceTrialResult {
        guard signed.device == trial.device, signed.source == trial.inputs.candidate,
              Date().timeIntervalSince(trial.reviewedAt) >= 0,
              Date().timeIntervalSince(trial.reviewedAt) <= 120,
              let uuid = UUID(uuidString: trial.device.value) else {
            throw EngineError(.renewal, .needsOwner, "Review the fixture update again before dispatch.")
        }
        let status = try await Task.detached(priority: .userInitiated) {
            try withTrialApp(signed: signed, review: review) { app, report in
                let candidate = try trialArtifact(app: app, report: report, signed: signed, review: review)
                guard candidate == trial.candidate else { throw SentinelTrialJournal.failure() }
                let inventory = MacCoreDeviceInventory()
                let installed = try inventory.requireReplacementTarget(device: trial.device,
                    transport: trial.transport, profileDevices: review.profile.devices, identifier: trial.identifier)
                let baseline = try SentinelEvidenceReader.read(device: trial.device, identifier: trial.identifier)
                guard installed.version == baseline.version, installed.build == baseline.build,
                      baseline == trial.baseline else {
                    throw EngineError(.renewal, .needsOwner, "Sentinel changed after update review. Review again.")
                }
                let root = try SentinelTrialJournal.location(device: trial.device, identifier: trial.identifier)
                let (cursor, previous) = try SentinelTrialJournal.current(root: root, evidence: baseline)
                let now = Date()
                guard previous.artifact == trial.prior,
                      previous.artifact.permitsUpdate(to: candidate, inputs: trial.inputs, now: now) else {
                    throw SentinelTrialJournal.failure()
                }
                if trial.transport == .network { try WirelessTrialGate.requireCableFree() }
                try SentinelTrialJournal.reserve(cursor.appendingPathComponent("renewal", isDirectory: true),
                    record: SentinelTrialRecord(artifact: candidate, baseline: baseline, recordedAt: now, updateInputs: trial.inputs))
                if trial.transport == .network { try WirelessTrialGate.requireCableFree() }
                return dispatchTrial(app: app, uuid: uuid)
            }
        }.value
        let inventory = MacCoreDeviceInventory()
        do {
            let observed = try await inventory.inspectApp(device: trial.device, identifier: trial.identifier)
            _ = try await inventory.matchProfileTarget(device: trial.device, transport: trial.transport,
                                                       profileDevices: review.profile.devices)
            if trial.transport == .network { try WirelessTrialGate.requireCableFree() }
            return MacDeviceTrialResult(toolReportedSuccess: status, installedObservation: observed, observedRouteAfter: true)
        } catch {
            return MacDeviceTrialResult(toolReportedSuccess: status, installedObservation: nil, observedRouteAfter: false)
        }
    }

    /// Reconcile without another lab run, including after a Mac restart. A valid
    /// journaled update and higher count with unchanged token are both required.
    public static func verifyFixtureUpdate(review: MacSigningReview, device: DeviceRecord.ID,
                                            transport: DeviceRecord.Transport) async throws -> MacVerifiedFixtureInstallation {
        try await Task.detached(priority: .utility) {
            let identifier = review.part.installedIdentifier
            let installed = try MacCoreDeviceInventory().requireReplacementTarget(device: device,
                transport: transport, profileDevices: review.profile.devices, identifier: identifier)
            let after = try SentinelEvidenceReader.read(device: device, identifier: identifier)
            let root = try SentinelTrialJournal.location(device: device, identifier: identifier)
            let (cursor, current) = try SentinelTrialJournal.current(root: root, evidence: after)
            guard let inputs = current.updateInputs, let before = current.baseline, after.retainsData(from: before),
                  current.artifact.source == review.source, current.artifact.source == inputs.candidate,
                  installed.version == after.version, installed.build == after.build,
                  current.artifact.profileSHA256 == review.profileDigest.sha256,
                  current.artifact.identity == review.identity.id, current.artifact.team == review.profile.metadata.team,
                  current.artifact.effectiveExpiry > Date() else {
                throw SentinelTrialJournal.failure()
            }
            let old = try SentinelTrialJournal.priorRecord(for: cursor)
            guard current.follows(old) else { throw SentinelTrialJournal.failure() }
            if transport == .network { try WirelessTrialGate.requireCableFree() }
            let continuity = DataEvidence(tokenBefore: before.token, countBefore: before.opens,
                                          tokenAfter: after.token, countAfter: after.opens, readAt: Date())
            return verifiedInstallation(review: review, device: device, record: current, evidence: continuity)
        }.value
    }
}
#endif
