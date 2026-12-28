import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Offline computer-free installation & recovery coordinator prototype.
// Reuses UpdateRoot, UpdateTrust, UpdatePackage, UpdateFile, UpdateJournal.Request,
// LaunchEvidence, PortalSnapshot, UpdateSigner, AppIDBudgetEstimator, and SigningDiagnostics.
//
// SAFETY: Pure state machine over injectable offline adapters. Performs NO network,
// Apple account, signing, packaging, or live device operations. Every external
// mutation is persisted before dispatch, and ambiguous results are NEVER auto-retried.

struct PairingHandoffEvidence: Equatable, Codable {
    let protocolType: VerifiedPairingProtocol
    let fingerprint: String
    let deviceUDID: String
    let minimuxerConnected: Bool
}

enum RecoveryReason: Equatable, Codable {
    case preDispatchCancelled
    case registrationNotSent(identifier: String)
    case registrationAmbiguous(identifier: String)
    case installAmbiguous(boot: String)
    case pairingMismatch
    case pairingRevokedOrExpired
    case certificateExpired
    case publisherNotAllowed
    case portalUnusable
    case quotaExhausted(needed: Int, remaining: Int)
    case compatibilityBlocked
}

struct RecoveryGuidance: Equatable {
    let reason: RecoveryReason
    let diagnostic: SigningDiagnostic
    let allowsAutoRetry: Bool
    let requiresNewBootOrStateCheck: Bool
    let preservesInstalledData: Bool
    let nextUserAction: String
}

enum BootstrapError: Error, Equatable {
    case busy
    case unreadable
    case activeAttempt
    case wrongPhase
    case publisherNotAllowed
    case staleRelease
    case certificateExpired
    case packageInvalid
    case pairingInvalid(PairingValidationError)
    case pairingIncompatible
    case compatibilityRefused
    case portalUnusable
    case notEnoughAppIDs
    case noBootSession
    case evidenceDoesNotMatch
    case ambiguousResult
}

struct BootstrapAdapters {
    /// Throws `UpdateJournal.NotSent` ONLY if the request certainly never left the device.
    /// Any other thrown error is treated as ambiguous (`.unknown`).
    let registerAppID: (String) throws -> Void
    /// Stages verified package bytes under a unique UUID staging identifier.
    let stagePackage: (UUID, URL) throws -> Void
    /// Submits the staged package to the installer. Returns true/false/nil purely for logging;
    /// none of them prove installation outcome without subsequent verification evidence.
    let installPackage: (UUID) throws -> Bool?
    /// Current device boot session identifier (must be non-empty).
    let currentBootID: () -> String?
}

final class BootstrapJournal {
    enum Phase: Codable, Equatable {
        case prepared
        case staging(UUID)
        case staged(UUID)
        case installing(boot: String, answer: Bool?)
        case installed
        case needsRecovery(RecoveryReason)
    }

    struct Attempt: Codable, Equatable {
        let id: UUID
        let method: BootstrapMethod
        let release: Data
        let acceptedRelease: AcceptedRelease
        let target: CopyIdentity
        let expectedDeviceUDID: String
        let expectedPairing: ValidatedPairingMetadata
        let certificateExpiresAt: Date
        let requiredRegistrations: [String]
        var registered: [String] = []
        var phase: Phase = .prepared

        var isFinished: Bool { phase == .installed }
    }

    enum NextStep: Equatable {
        case none
        case register(String)
        case checkRegistration(String)
        case stage
        case install
        case restartAndVerify
        case recover(RecoveryReason)
    }

    private struct Record: Codable {
        var schema = 1
        var keys: AcceptedKeys?
        var accepted: AcceptedRelease?
        var attempt: Attempt?
        /// Account-scoped pending App ID requests; survive abandonment just like UpdateJournal.
        var requests: [UpdateJournal.Request] = []
    }

    static let maxBytes = 1024 * 1024
    private let folder: URL
    private let root: UpdateRoot
    private let channel: String
    private let os: OperatingSystemVersion
    private let lock: Int32
    private var record: Record

    var attempt: Attempt? { record.attempt }
    var accepted: AcceptedRelease? { record.accepted }
    var openRequests: [UpdateJournal.Request] { record.requests.filter { $0.state == .unknown } }
    var allRequests: [UpdateJournal.Request] { record.requests }

    init(folder: URL, root: UpdateRoot, channel: String, os: OperatingSystemVersion) throws {
        let lockPath = folder.appendingPathComponent("bootstrap.lock").path
        let fd = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw BootstrapError.unreadable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw BootstrapError.busy
        }
        do {
            record = try Self.load(folder.appendingPathComponent("bootstrap.json"))
        } catch {
            close(fd)
            throw error
        }
        self.lock = fd
        self.folder = folder
        self.root = root
        self.channel = channel
        self.os = os
    }

    deinit { close(lock) }

    private static func load(_ url: URL) throws -> Record {
        var info = stat()
        errno = 0
        if lstat(url.path, &info) != 0, errno == ENOENT { return Record() }
        guard let data = try? UpdateFile.read(url, maxBytes: maxBytes),
              let decoded = try? JSONDecoder().decode(Record.self, from: data),
              decoded.schema == 1 else {
            throw BootstrapError.unreadable
        }
        return decoded
    }

    private func save(_ change: (inout Record) -> Void) throws {
        var next = record
        change(&next)
        let data = try JSONEncoder().encode(next)
        guard data.count <= Self.maxBytes else { throw BootstrapError.unreadable }
        do {
            try UpdateFile.write(data, to: folder.appendingPathComponent("bootstrap.json")) {
                record = next
            }
        } catch {
            throw BootstrapError.unreadable
        }
    }

    private func setPhase(_ phase: Phase) throws {
        try save { $0.attempt?.phase = phase }
    }

    func adopt(_ keys: PublisherKeys) throws {
        try keys.accepted.follow(record.keys)
        try save {
            $0.keys = keys.accepted
            if let release = $0.accepted, !keys.accepted.publishers.contains(release.publisher) {
                $0.accepted = nil
            }
        }
    }

    var next: NextStep {
        guard let attempt = record.attempt else { return .none }
        switch attempt.phase {
        case .prepared:
            guard let id = attempt.requiredRegistrations.first(where: { !attempt.registered.contains($0) }) else {
                return .stage
            }
            let isOpen = openRequests.contains {
                $0.team == attempt.target.team && $0.identifier.lowercased() == id.lowercased()
            }
            return isOpen ? .checkRegistration(id) : .register(id)
        case .staging:
            return .stage
        case .staged:
            return .install
        case .installing:
            return .restartAndVerify
        case .needsRecovery(let reason):
            return .recover(reason)
        case .installed:
            return .none
        }
    }

    /// Re-verifies root -> publisher key list -> signed manifest -> certificate expiry before every external step.
    private func checkPermission(release releaseData: Data, expectedAccepted: AcceptedRelease, certExpiresAt: Date, at now: Date) throws {
        guard let keyListData = record.keys?.file else { throw BootstrapError.publisherNotAllowed }
        let keys: PublisherKeys
        let current: VerifiedRelease
        do {
            keys = try root.verify(keyListData, accepted: record.keys, now: now)
            current = try UpdateTrust(publishers: keys, channel: channel).verify(releaseData, accepted: nil, os: os, now: now)
        } catch {
            throw BootstrapError.publisherNotAllowed
        }
        guard current.accepted == expectedAccepted else { throw BootstrapError.publisherNotAllowed }
        guard certExpiresAt > now else { throw BootstrapError.certificateExpired }
    }

    func begin(
        release: VerifiedRelease,
        packageURL: URL,
        target: CopyIdentity,
        expectedDeviceUDID: String,
        pairingData: Data,
        preferredProtocol: VerifiedPairingProtocol? = nil,
        signer: UpdateSigner,
        portal: PortalSnapshot,
        capability: BootstrapCapability,
        at now: Date
    ) throws -> InstallCompatibilityReport {
        if let current = record.attempt, !current.isFinished {
            throw BootstrapError.activeAttempt
        }
        guard !expectedDeviceUDID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BootstrapError.compatibilityRefused
        }
        try checkPermission(release: release.file, expectedAccepted: release.accepted, certExpiresAt: signer.expiresAt, at: now)
        if let prevAccepted = record.accepted {
            guard release.accepted.sequence > prevAccepted.sequence
                    || (release.accepted.sequence == prevAccepted.sequence && release.accepted.digest == prevAccepted.digest) else {
                throw BootstrapError.staleRelease
            }
        }

        // Validate pairing record without exposing raw keys/certs.
        let pairingMeta: ValidatedPairingMetadata
        do {
            pairingMeta = try PairingRecordValidator.validate(
                data: pairingData,
                preferred: preferredProtocol,
                expectedUDID: expectedDeviceUDID,
                os: os
            )
        } catch let err as PairingValidationError {
            throw BootstrapError.pairingInvalid(err)
        }

        // Verify actual archive bytes against the signed manifest before proceeding.
        do {
            _ = try UpdatePackage.inspect(packageURL, release: release)
        } catch {
            throw BootstrapError.packageInvalid
        }

        let effectiveCapability = BootstrapCapability(
            os: os,
            verifiedOnDevicePairingMajorVersions: capability.verifiedOnDevicePairingMajorVersions,
            hasUserConsentedTerminal: capability.hasUserConsentedTerminal,
            existingPairing: pairingMeta,
            activeHostAppsOnDevice: capability.activeHostAppsOnDevice,
            maxActiveAppSlots: capability.maxActiveAppSlots,
            availableDiskBytes: capability.availableDiskBytes,
            requiredDiskBytes: capability.requiredDiskBytes
        )
        let report = InstallCompatibilityEvaluator.evaluate(
            release: release,
            target: target,
            signer: signer,
            portal: portal,
            pendingRequests: record.requests,
            capability: effectiveCapability,
            now: now
        )
        guard case .compatible = report.status else {
            throw BootstrapError.compatibilityRefused
        }

        let missing = report.budgetEstimate.missingIDsToRegister
        try save {
            $0.accepted = release.accepted
            $0.attempt = Attempt(
                id: UUID(),
                method: report.selectedMethod,
                release: release.file,
                acceptedRelease: release.accepted,
                target: target,
                expectedDeviceUDID: expectedDeviceUDID,
                expectedPairing: pairingMeta,
                certificateExpiresAt: signer.expiresAt,
                requiredRegistrations: missing
            )
        }
        return report
    }

    /// Only permitted before `.installing`. Pending `.unknown` App ID requests are intentionally preserved.
    func abandon() throws {
        switch record.attempt?.phase {
        case .prepared,
             .staging(_),
             .staged(_),
             .needsRecovery(.registrationNotSent(_)),
             .needsRecovery(.pairingMismatch),
             .needsRecovery(.pairingRevokedOrExpired),
             .needsRecovery(.certificateExpired),
             .needsRecovery(.publisherNotAllowed),
             .needsRecovery(.portalUnusable),
             .needsRecovery(.quotaExhausted(_, _)),
             .needsRecovery(.compatibilityBlocked):
            try save { $0.attempt = nil }
        default:
            throw BootstrapError.wrongPhase
        }
    }

    func registerNext(at now: Date, portal: PortalSnapshot, adapters: BootstrapAdapters) throws {
        guard case .register(let identifier) = next, let attempt = record.attempt else {
            throw BootstrapError.wrongPhase
        }
        do {
            try checkPermission(release: attempt.release, expectedAccepted: attempt.acceptedRelease, certExpiresAt: attempt.certificateExpiresAt, at: now)
        } catch let err as BootstrapError {
            if err == .certificateExpired { try? setPhase(.needsRecovery(.certificateExpired)) }
            if err == .publisherNotAllowed { try? setPhase(.needsRecovery(.publisherNotAllowed)) }
            throw err
        }

        let team = attempt.target.team
        let sameTeamRequests = record.requests.filter { $0.team == team }
        guard portal.isCurrent(team, at: now),
              sameTeamRequests.allSatisfy({ portal.takenAt > max($0.askedAt, $0.checkedAt ?? $0.askedAt) }) else {
            throw BootstrapError.portalUnusable
        }

        if portal.contains(identifier) {
            return try save { Self.settle(identifier, team: team, in: &$0) }
        }

        let wanted = attempt.requiredRegistrations.filter { !attempt.registered.contains($0) }
            + openRequests.filter { $0.team == team }.map(\.identifier)
        let reservedNeeded = Set(wanted.filter { !portal.contains($0) }.map { $0.lowercased() }).count
        guard let remaining = portal.remaining, remaining >= 0, reservedNeeded <= remaining else {
            throw BootstrapError.notEnoughAppIDs
        }

        // Persist intent as .unknown BEFORE invoking the external adapter.
        try save {
            $0.requests.removeAll { $0.team == team && $0.identifier.lowercased() == identifier.lowercased() }
            $0.requests.append(UpdateJournal.Request(team: team, identifier: identifier, askedAt: now, state: .unknown))
        }

        do {
            try adapters.registerAppID(identifier)
        } catch is UpdateJournal.NotSent {
            try save { rec in
                for i in rec.requests.indices where rec.requests[i].team == team && rec.requests[i].identifier.lowercased() == identifier.lowercased() {
                    rec.requests[i].state = .notSent
                }
            }
            throw BootstrapError.wrongPhase
        } catch {
            // Leave persisted as .unknown; never auto-retry.
            throw BootstrapError.ambiguousResult
        }

        // Even a non-throwing call does not prove settlement until a fresh portal snapshot confirms it.
        // Leave state as .unknown so checkRegistrations settles it from trustworthy evidence.
    }

    /// Settles any open `.unknown` requests found in a strictly-newer portal snapshot.
    /// Absent IDs remain open and are never assumed unsent.
    func checkRegistrations(portal: PortalSnapshot, at now: Date) throws -> [String] {
        guard !openRequests.isEmpty else { throw BootstrapError.wrongPhase }
        let eligible = openRequests.filter {
            $0.team == portal.team && portal.takenAt > max($0.askedAt, $0.checkedAt ?? $0.askedAt)
        }
        guard portal.isCurrent(portal.team, at: now), !eligible.isEmpty else {
            throw BootstrapError.portalUnusable
        }
        let found = eligible.map(\.identifier).filter { portal.contains($0) }
        try save { rec in
            for id in found {
                Self.settle(id, team: portal.team, in: &rec)
            }
            for i in rec.requests.indices {
                if eligible.contains(where: { $0.team == rec.requests[i].team && $0.identifier.lowercased() == rec.requests[i].identifier.lowercased() })
                    && rec.requests[i].state == .unknown {
                    rec.requests[i].checks += 1
                    rec.requests[i].checkedAt = portal.takenAt
                }
            }
        }
        return found
    }

    func stage(packageURL: URL, at now: Date, adapters: BootstrapAdapters) throws -> UUID {
        guard case .stage = next, let attempt = record.attempt else {
            throw BootstrapError.wrongPhase
        }
        try checkPermission(release: attempt.release, expectedAccepted: attempt.acceptedRelease, certExpiresAt: attempt.certificateExpiresAt, at: now)
        let release: VerifiedRelease
        do {
            let keys = try root.verify(record.keys!.file, accepted: record.keys, now: now)
            release = try UpdateTrust(publishers: keys, channel: channel).verify(attempt.release, accepted: nil, os: os, now: now)
            _ = try UpdatePackage.inspect(packageURL, release: release)
        } catch {
            throw BootstrapError.packageInvalid
        }

        let stagingID = UUID()
        try setPhase(.staging(stagingID))
        try adapters.stagePackage(stagingID, packageURL)
        try setPhase(.staged(stagingID))
        return stagingID
    }

    func install(at now: Date, adapters: BootstrapAdapters) throws {
        guard case .staged(let stagingID) = record.attempt?.phase, let attempt = record.attempt else {
            throw BootstrapError.wrongPhase
        }
        try checkPermission(release: attempt.release, expectedAccepted: attempt.acceptedRelease, certExpiresAt: attempt.certificateExpiresAt, at: now)
        guard let boot = adapters.currentBootID(), !boot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BootstrapError.noBootSession
        }

        // Persist .installing(boot, answer: nil) BEFORE dispatching the installer.
        try setPhase(.installing(boot: boot, answer: nil))
        do {
            let answer = try adapters.installPackage(stagingID)
            try setPhase(.installing(boot: boot, answer: answer))
        } catch {
            // Keep .installing(boot, answer: nil) so recovery knows a dispatch may have occurred.
            throw BootstrapError.ambiguousResult
        }
    }

    /// Requires trustworthy post-install evidence: a new boot session (or explicit fresh launch
    /// after restart), matching exact target CopyIdentity, dataReady == true, and verified pairing handoff.
    func confirmInstalled(launch: LaunchEvidence, pairingHandoff: PairingHandoffEvidence) throws {
        guard let attempt = record.attempt else { throw BootstrapError.wrongPhase }
        let installBoot: String
        switch attempt.phase {
        case .installing(let boot, _):
            installBoot = boot
        case .needsRecovery(.installAmbiguous(let boot)):
            installBoot = boot
        default:
            throw BootstrapError.wrongPhase
        }

        guard launch.boot != installBoot, !launch.boot.isEmpty else {
            throw BootstrapError.evidenceDoesNotMatch
        }
        guard launch.identity == attempt.target, launch.dataReady else {
            throw BootstrapError.evidenceDoesNotMatch
        }
        guard pairingHandoff.protocolType == attempt.expectedPairing.protocolType,
              pairingHandoff.fingerprint == attempt.expectedPairing.fingerprint,
              pairingHandoff.deviceUDID.lowercased() == attempt.expectedDeviceUDID.lowercased(),
              pairingHandoff.minimuxerConnected else {
            try setPhase(.needsRecovery(.pairingMismatch))
            throw BootstrapError.evidenceDoesNotMatch
        }
        try setPhase(.installed)
    }

    /// Marks an ambiguous install or pairing failure for explicit user-guided recovery.
    func recordRecovery(_ reason: RecoveryReason) throws {
        guard record.attempt != nil else { throw BootstrapError.wrongPhase }
        try setPhase(.needsRecovery(reason))
    }

    /// Maps a recovery reason + optional typed error through Phase 4 `SigningDiagnostics` provenance rules.
    static func recoveryGuidance(
        for reason: RecoveryReason,
        errorInput: SigningErrorInput? = nil
    ) -> RecoveryGuidance {
        let diag: SigningDiagnostic
        if let errorInput {
            diag = SigningDiagnostics.classify(errorInput)
        } else {
            switch reason {
            case .preDispatchCancelled:
                diag = SigningDiagnostics.classify(.init(source: "SideStore", code: "userCancelled", transactionState: .notDispatched))
            case .registrationNotSent:
                diag = SigningDiagnostics.classify(.init(source: "SideStore", code: "noConnection", transactionState: .notDispatched))
            case .registrationAmbiguous:
                diag = SigningDiagnostics.classify(.init(source: "UpdateJournal", code: "unansweredAppIDRequest", transactionState: .dispatchedOrUncertain))
            case .installAmbiguous:
                diag = SigningDiagnostics.classify(.init(source: "SideStore", code: "unknownResult", transactionState: .dispatchedOrUncertain))
            case .pairingMismatch, .pairingRevokedOrExpired:
                diag = SigningDiagnostics.classify(.init(source: "Minimuxer", code: "invalidPairing", transactionState: .notDispatched))
            case .certificateExpired:
                diag = SigningDiagnostics.classify(.init(source: "SideStore", code: "certificateExpired", transactionState: .notDispatched))
            case .publisherNotAllowed:
                diag = SigningDiagnostics.classify(.init(source: "UpdateJournal", code: "needsRecovery", transactionState: .notDispatched))
            case .portalUnusable:
                diag = SigningDiagnostics.classify(.init(source: "SideStore", code: "timedOut", transactionState: .notDispatched))
            case .quotaExhausted:
                diag = SigningDiagnostics.classify(.init(source: "UpdateJournal", code: "notEnoughAppIDs", transactionState: .notDispatched))
            case .compatibilityBlocked:
                diag = SigningDiagnostics.classify(.init(source: "SideStore", code: "invalidApp", transactionState: .notDispatched))
            }
        }

        let requiresCheck: Bool
        let nextAction: String
        switch reason {
        case .preDispatchCancelled:
            requiresCheck = false
            nextAction = "No external changes were sent. Restart setup whenever you are ready."
        case .registrationNotSent(let id):
            requiresCheck = true
            nextAction = "Refresh the Apple Developer portal snapshot before retrying registration of \(id)."
        case .registrationAmbiguous(let id):
            requiresCheck = true
            nextAction = "Do not re-send registration for \(id). Check the portal list after the backoff interval."
        case .installAmbiguous:
            requiresCheck = true
            nextAction = "Do not automatically reinstall. Restart the device and verify installed identity and pairing state."
        case .pairingMismatch:
            requiresCheck = true
            nextAction = "Import or create a pairing record matching this exact device UDID before retrying handoff."
        case .pairingRevokedOrExpired:
            requiresCheck = true
            nextAction = "Pairing record is no longer accepted (e.g., after an iOS update). Re-pair the device; installed data is preserved."
        case .certificateExpired:
            requiresCheck = false
            nextAction = "Renew or replace the signing certificate as a separate explicit action."
        case .publisherNotAllowed:
            requiresCheck = false
            nextAction = "Fetch a freshly root-authenticated publisher key list and release manifest."
        case .portalUnusable:
            requiresCheck = true
            nextAction = "Wait for a complete, fresh Apple Developer portal snapshot before continuing."
        case .quotaExhausted(let needed, let remaining):
            requiresCheck = false
            nextAction = "Need \(needed) App IDs but only \(remaining) remain. Wait for rolling 7-day slots or review optional extensions."
        case .compatibilityBlocked:
            requiresCheck = false
            nextAction = "Review compatibility blockers or use the documented computer-assisted installation fallback."
        }

        return RecoveryGuidance(
            reason: reason,
            diagnostic: diag,
            allowsAutoRetry: false,
            requiresNewBootOrStateCheck: requiresCheck,
            preservesInstalledData: true,
            nextUserAction: nextAction
        )
    }

    private static func settle(_ identifier: String, team: String, in record: inout Record) {
        record.requests.removeAll { $0.team == team && $0.identifier.lowercased() == identifier.lowercased() }
        if var attempt = record.attempt, attempt.target.team == team,
           !attempt.registered.contains(where: { $0.lowercased() == identifier.lowercased() }) {
            attempt.registered.append(identifier)
            record.attempt = attempt
        }
    }
}
