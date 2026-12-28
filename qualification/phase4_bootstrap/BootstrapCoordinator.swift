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
// NOTE ON LEDGER INTEGRATION: This prototype uses `SharedAccountLedger` so bootstrap
// and simulated updater flows share one durable account-scoped lock, publisher-key/
// rollback state, and pending App ID request ledger. Before any live app wiring,
// Claude's UpdateJournal and BootstrapJournal must be unified onto one single ledger
// (do NOT ship separate bootstrap.json and update.json account ledgers).
//
// SAFETY: Pure state machine over injectable offline adapters. Zero network, Apple
// account, signing, packaging, or live device operations.

struct PairingHandoffEvidence: Equatable, Codable, CustomStringConvertible {
    let protocolType: VerifiedPairingProtocol
    let rawDigest: String
    let canonicalFingerprint: String
    let deviceUDID: String
    let minimuxerConnected: Bool

    var redactedSummary: String {
        "PairingHandoff(protocol: \(protocolType.rawValue), connected: \(minimuxerConnected))"
    }

    var description: String { redactedSummary }
}

/// Immutable receipt binding a staged artifact snapshot to one attempt, device, signer, and digest.
struct StagedArtifactReceipt: Codable, Equatable {
    let stagingID: UUID
    let attemptID: UUID
    let deviceUDID: String
    let variant: UpdateVariant
    let artifactSize: Int
    let artifactSHA256: String
    let signerTeam: String
    let certificateSerial: String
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
    case signerMismatch
    case certificateExpired
    case packageInvalid
    case stagedReceiptMismatch
    case pairingRequired
    case pairingInvalid(PairingValidationError)
    case pairingDeviceMismatch
    case compatibilityRefused
    case portalUnusable
    case notEnoughAppIDs
    case noBootSession
    case evidenceDoesNotMatch
    case ambiguousResult
}

struct BootstrapAdapters {
    /// Throws `UpdateJournal.NotSent` ONLY if the request certainly never left the device.
    let registerAppID: (String) throws -> Void
    /// Receives an immutable private copy of the verified artifact and must return a matching receipt.
    let stagePackage: (UUID, URL, StagedArtifactReceipt) throws -> StagedArtifactReceipt
    /// Submits the staged package to the installer. Answer is logged only; never proves outcome.
    let installPackage: (UUID) throws -> Bool?
    /// Current device boot session identifier (must be non-empty).
    let currentBootID: () -> String?
}

/// Shared durable account-scoped state across update and bootstrap flows.
/// Holds publisher trust, rollback floor, and unsettled App ID requests under one lock.
final class SharedAccountLedger {
    struct State: Codable {
        var schema = 1
        var keys: AcceptedKeys?
        var acceptedRelease: AcceptedRelease?
        var requests: [UpdateJournal.Request] = []
    }

    static let maxBytes = 1024 * 1024
    private let folder: URL
    private let lockFD: Int32
    private(set) var state: State

    init(folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lockPath = folder.appendingPathComponent("account-ledger.lock").path
        let fd = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw BootstrapError.unreadable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw BootstrapError.busy
        }
        do {
            state = try Self.load(folder.appendingPathComponent("account-ledger.json"))
        } catch {
            close(fd)
            throw error
        }
        self.folder = folder
        self.lockFD = fd
    }

    deinit { close(lockFD) }

    private static func load(_ url: URL) throws -> State {
        var info = stat()
        errno = 0
        if lstat(url.path, &info) != 0, errno == ENOENT { return State() }
        guard let data = try? UpdateFile.read(url, maxBytes: maxBytes),
              let decoded = try? JSONDecoder().decode(State.self, from: data),
              decoded.schema == 1 else {
            throw BootstrapError.unreadable
        }
        return decoded
    }

    func update(_ change: (inout State) -> Void) throws {
        var next = state
        change(&next)
        let data = try JSONEncoder().encode(next)
        guard data.count <= Self.maxBytes else { throw BootstrapError.unreadable }
        do {
            try UpdateFile.write(data, to: folder.appendingPathComponent("account-ledger.json")) {
                state = next
            }
        } catch {
            throw BootstrapError.unreadable
        }
    }

    var openRequests: [UpdateJournal.Request] { state.requests.filter { $0.state == .unknown } }

    /// Records a cross-flow pending App ID request (e.g., from an update flow) so bootstrap sees it.
    func recordPendingRequest(_ request: UpdateJournal.Request) throws {
        try update { st in
            st.requests.removeAll { $0.team == request.team && $0.identifier.lowercased() == request.identifier.lowercased() }
            st.requests.append(request)
        }
    }
}

final class BootstrapJournal {
    enum Phase: Codable, Equatable {
        case prepared
        case staging(UUID)
        case staged(UUID)
        /// Dispatch state is monotonic and NEVER overwritten by recoveryReason.
        case installing(boot: String, answer: Bool?)
        case installed
    }

    struct Attempt: Codable, Equatable {
        let id: UUID
        let method: BootstrapMethod
        let release: Data
        let acceptedRelease: AcceptedRelease
        let variant: UpdateVariant
        /// Derived canonically from the verified manifest + explicit mapping (never caller-supplied CopyIdentity).
        let target: CopyIdentity
        let expectedDeviceUDID: String
        let signerTeam: String
        let certificateSerial: String
        let certificateExpiresAt: Date
        /// Set only after structural validation AND device-side pairing verification succeed.
        var verifiedPairing: ValidatedPairingMetadata?
        /// Exact immutable snapshot receipt bound to this attempt, device, signer, and artifact digest.
        var stagedReceipt: StagedArtifactReceipt?
        let requiredRegistrations: [String]
        var registered: [String] = []
        /// Set durably BEFORE installer dispatch and NEVER cleared.
        var installDispatched: Bool = false
        var installBoot: String?
        /// Advisory diagnostic/recovery label ONLY; never erases `installDispatched` or `installBoot`.
        var recoveryReason: RecoveryReason?
        var phase: Phase = .prepared

        var isFinished: Bool { phase == .installed }
    }

    enum NextStep: Equatable {
        case none
        case acquirePairing
        case register(String)
        case checkRegistration(String)
        case stage
        case install
        case restartAndVerify
        case recover(RecoveryReason)
    }

    private struct Record: Codable {
        var schema = 1
        var attempt: Attempt?
    }

    static let maxBytes = 1024 * 1024
    private let folder: URL
    private let stagingFolder: URL
    private let ledger: SharedAccountLedger
    private let root: UpdateRoot
    private let channel: String
    private let os: OperatingSystemVersion
    private let lockFD: Int32
    private var record: Record

    var attempt: Attempt? { record.attempt }
    var accepted: AcceptedRelease? { ledger.state.acceptedRelease }
    var openRequests: [UpdateJournal.Request] { ledger.openRequests }
    var allRequests: [UpdateJournal.Request] { ledger.state.requests }

    init(folder: URL, ledger: SharedAccountLedger, root: UpdateRoot, channel: String, os: OperatingSystemVersion) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let staging = folder.appendingPathComponent("staged", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let lockPath = folder.appendingPathComponent("bootstrap-attempt.lock").path
        let fd = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw BootstrapError.unreadable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw BootstrapError.busy
        }
        do {
            record = try Self.load(folder.appendingPathComponent("bootstrap-attempt.json"))
        } catch {
            close(fd)
            throw error
        }
        self.folder = folder
        self.stagingFolder = staging
        self.ledger = ledger
        self.root = root
        self.channel = channel
        self.os = os
        self.lockFD = fd
    }

    deinit { close(lockFD) }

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
            try UpdateFile.write(data, to: folder.appendingPathComponent("bootstrap-attempt.json")) {
                record = next
            }
        } catch {
            throw BootstrapError.unreadable
        }
    }

    func adopt(_ keys: PublisherKeys) throws {
        try keys.accepted.follow(ledger.state.keys)
        try ledger.update { st in
            st.keys = keys.accepted
            if let release = st.acceptedRelease, !keys.accepted.publishers.contains(release.publisher) {
                st.acceptedRelease = nil
            }
        }
    }

    var next: NextStep {
        guard let attempt = record.attempt else { return .none }
        if attempt.phase == .installed { return .none }
        if let reason = attempt.recoveryReason { return .recover(reason) }
        switch attempt.phase {
        case .prepared:
            if attempt.verifiedPairing == nil { return .acquirePairing }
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
        case .installed:
            return .none
        }
    }

    private func verifyPermission(release releaseData: Data, expectedAccepted: AcceptedRelease, certExpiresAt: Date, at now: Date) throws -> VerifiedRelease {
        guard let keyListData = ledger.state.keys?.file else { throw BootstrapError.publisherNotAllowed }
        let current: VerifiedRelease
        do {
            let keys = try root.verify(keyListData, accepted: ledger.state.keys, now: now)
            current = try UpdateTrust(publishers: keys, channel: channel).verify(releaseData, accepted: nil, os: os, now: now)
        } catch {
            throw BootstrapError.publisherNotAllowed
        }
        guard current.accepted == expectedAccepted else { throw BootstrapError.publisherNotAllowed }
        guard certExpiresAt > now else { throw BootstrapError.certificateExpired }
        return current
    }

    private func verifySigner(_ signer: UpdateSigner, matches attempt: Attempt, at now: Date) throws {
        guard signer.team == attempt.signerTeam,
              signer.certificateSerial == attempt.certificateSerial,
              signer.hasPrivateKey else {
            throw BootstrapError.signerMismatch
        }
        guard signer.expiresAt > now, attempt.certificateExpiresAt > now else {
            throw BootstrapError.certificateExpired
        }
    }

    /// Step 1: Preflight and honest method selection (no pairing bytes forced here, so
    /// experimental `.onDeviceLoopbackPairing` is genuinely reachable when qualified + consented).
    /// Derives canonical `CopyIdentity` strictly from the verified manifest + explicit mapping.
    func begin(
        release: VerifiedRelease,
        packageURL: URL,
        mapping: BootstrapIdentityMapping,
        expectedDeviceUDID: String,
        signer: UpdateSigner,
        portal: PortalSnapshot,
        capability: BootstrapCapability,
        allowFallbackMethod: Bool = false,
        at now: Date
    ) throws -> InstallCompatibilityReport {
        if let current = record.attempt, !current.isFinished {
            throw BootstrapError.activeAttempt
        }
        let cleanUDID = expectedDeviceUDID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUDID.isEmpty else { throw BootstrapError.compatibilityRefused }
        _ = try verifyPermission(release: release.file, expectedAccepted: release.accepted, certExpiresAt: signer.expiresAt, at: now)
        if let prevAccepted = ledger.state.acceptedRelease {
            guard release.accepted.sequence > prevAccepted.sequence
                    || (release.accepted.sequence == prevAccepted.sequence && release.accepted.digest == prevAccepted.digest) else {
                throw BootstrapError.staleRelease
            }
        }

        // Verify actual archive bytes against the signed manifest before proceeding.
        do {
            _ = try UpdatePackage.inspect(packageURL, release: release)
        } catch {
            throw BootstrapError.packageInvalid
        }

        let report = InstallCompatibilityEvaluator.evaluate(
            release: release,
            mapping: mapping,
            signer: signer,
            portal: portal,
            pendingRequests: ledger.state.requests,
            capability: capability,
            now: now
        )
        let acceptedMethod: BootstrapMethod
        switch report.status {
        case .compatible(let method):
            acceptedMethod = method
        case .compatibleWithFallback(let method, _):
            guard allowFallbackMethod else { throw BootstrapError.compatibilityRefused }
            acceptedMethod = method
        case .incompatible:
            throw BootstrapError.compatibilityRefused
        }
        guard let target = report.derivedTarget, let budget = report.budgetEstimate else {
            throw BootstrapError.compatibilityRefused
        }

        let missing = budget.missingIDsToRegister
        try ledger.update { st in st.acceptedRelease = release.accepted }
        try save { rec in
            rec.attempt = Attempt(
                id: UUID(),
                method: acceptedMethod,
                release: release.file,
                acceptedRelease: release.accepted,
                variant: release.manifest.variant,
                target: target,
                expectedDeviceUDID: cleanUDID,
                signerTeam: signer.team,
                certificateSerial: signer.certificateSerial,
                certificateExpiresAt: signer.expiresAt,
                verifiedPairing: nil,
                stagedReceipt: nil,
                requiredRegistrations: missing
            )
        }
        return report
    }

    /// Step 2 (pre-dispatch gate): structurally validate strict pairing bytes AND authenticate
    /// the pairing against the actual device identity/connectivity before ANY mutation.
    func acquireAndVerifyPairing(
        data: Data,
        preferred: VerifiedPairingProtocol? = nil,
        verifier: PairingDeviceVerifier,
        at now: Date
    ) throws -> ValidatedPairingMetadata {
        guard let attempt = record.attempt, attempt.phase == .prepared, !attempt.installDispatched else {
            throw BootstrapError.wrongPhase
        }
        _ = try verifyPermission(release: attempt.release, expectedAccepted: attempt.acceptedRelease, certExpiresAt: attempt.certificateExpiresAt, at: now)

        let metadata: ValidatedPairingMetadata
        do {
            metadata = try PairingRecordValidator.validate(
                data: data,
                preferred: preferred,
                expectedUDID: attempt.expectedDeviceUDID,
                os: os,
                strictKeys: true
            )
        } catch let err as PairingValidationError {
            throw BootstrapError.pairingInvalid(err)
        }

        let proof = try verifier.verifyPairing(
            approvedBytes: data,
            metadata: metadata,
            expectedDeviceUDID: attempt.expectedDeviceUDID
        )
        guard proof.deviceAuthenticated,
              proof.minimuxerConnected,
              proof.protocolType == metadata.protocolType,
              proof.verifiedRawDigest == metadata.rawDigest,
              proof.authenticatedDeviceUDID.lowercased() == attempt.expectedDeviceUDID.lowercased() else {
            throw BootstrapError.pairingDeviceMismatch
        }

        try save { rec in
            rec.attempt?.verifiedPairing = metadata
            rec.attempt?.recoveryReason = nil
        }
        return metadata
    }

    /// Only permitted when installer dispatch has NEVER occurred.
    /// Pending `.unknown` App ID requests remain preserved in the shared account ledger.
    func abandon() throws {
        guard let attempt = record.attempt, !attempt.isFinished else {
            throw BootstrapError.wrongPhase
        }
        guard !attempt.installDispatched else {
            throw BootstrapError.wrongPhase
        }
        switch attempt.phase {
        case .prepared, .staging(_), .staged(_):
            try save { $0.attempt = nil }
        case .installing, .installed:
            throw BootstrapError.wrongPhase
        }
    }

    func registerNext(at now: Date, signer: UpdateSigner, portal: PortalSnapshot, adapters: BootstrapAdapters) throws {
        guard let attempt = record.attempt, attempt.phase == .prepared, !attempt.installDispatched else {
            throw BootstrapError.wrongPhase
        }
        guard attempt.verifiedPairing != nil else { throw BootstrapError.pairingRequired }
        guard case .register(let identifier) = next else { throw BootstrapError.wrongPhase }
        do {
            _ = try verifyPermission(release: attempt.release, expectedAccepted: attempt.acceptedRelease, certExpiresAt: attempt.certificateExpiresAt, at: now)
            try verifySigner(signer, matches: attempt, at: now)
        } catch let err as BootstrapError {
            if err == .certificateExpired { try? recordRecovery(.certificateExpired) }
            if err == .publisherNotAllowed { try? recordRecovery(.publisherNotAllowed) }
            throw err
        }

        let team = attempt.target.team
        let sameTeamRequests = ledger.state.requests.filter { $0.team == team }
        guard portal.isCurrent(team, at: now),
              sameTeamRequests.allSatisfy({ portal.takenAt > max($0.askedAt, $0.checkedAt ?? $0.askedAt) }) else {
            throw BootstrapError.portalUnusable
        }

        if portal.contains(identifier) {
            return try settle(identifier, team: team)
        }

        // Match #27 reserve-all rule across the shared account ledger.
        let wanted = attempt.requiredRegistrations.filter { !attempt.registered.contains($0) }
            + openRequests.filter { $0.team == team }.map(\.identifier)
        let reservedNeeded = Set(wanted.filter { !portal.contains($0) }.map { $0.lowercased() }).count
        guard let remaining = portal.remaining, remaining >= 0, reservedNeeded <= remaining else {
            throw BootstrapError.notEnoughAppIDs
        }

        // Persist intent as .unknown in the shared account ledger BEFORE calling the adapter.
        try ledger.recordPendingRequest(UpdateJournal.Request(team: team, identifier: identifier, askedAt: now, state: .unknown))

        do {
            try adapters.registerAppID(identifier)
        } catch is UpdateJournal.NotSent {
            try ledger.update { st in
                for i in st.requests.indices where st.requests[i].team == team && st.requests[i].identifier.lowercased() == identifier.lowercased() {
                    st.requests[i].state = .notSent
                }
            }
            throw BootstrapError.wrongPhase
        } catch {
            throw BootstrapError.ambiguousResult
        }
    }

    func checkRegistrations(portal: PortalSnapshot, at now: Date) throws -> [String] {
        guard !openRequests.isEmpty else { throw BootstrapError.wrongPhase }
        let eligible = openRequests.filter {
            $0.team == portal.team && portal.takenAt > max($0.askedAt, $0.checkedAt ?? $0.askedAt)
        }
        guard portal.isCurrent(portal.team, at: now), !eligible.isEmpty else {
            throw BootstrapError.portalUnusable
        }
        let found = eligible.map(\.identifier).filter { portal.contains($0) }
        try ledger.update { st in
            for id in found {
                st.requests.removeAll { $0.team == portal.team && $0.identifier.lowercased() == id.lowercased() }
            }
            for i in st.requests.indices {
                if eligible.contains(where: { $0.team == st.requests[i].team && $0.identifier.lowercased() == st.requests[i].identifier.lowercased() })
                    && st.requests[i].state == .unknown {
                    st.requests[i].checks += 1
                    st.requests[i].checkedAt = portal.takenAt
                }
            }
        }
        if !found.isEmpty {
            try save { rec in
                if var att = rec.attempt, att.target.team == portal.team {
                    for id in found where !att.registered.contains(where: { $0.lowercased() == id.lowercased() }) {
                        att.registered.append(id)
                    }
                    rec.attempt = att
                }
            }
        }
        return found
    }

    /// Reconciles all target IDs against a fresh portal snapshot, copies the verified artifact
    /// into an immutable private file, verifies the copy, and binds the returned `StagedArtifactReceipt`.
    func stage(packageURL: URL, signer: UpdateSigner, portal: PortalSnapshot, at now: Date, adapters: BootstrapAdapters) throws -> StagedArtifactReceipt {
        guard let attempt = record.attempt, !attempt.installDispatched else { throw BootstrapError.wrongPhase }
        guard attempt.verifiedPairing != nil else { throw BootstrapError.pairingRequired }
        guard case .stage = next else { throw BootstrapError.wrongPhase }

        let release = try verifyPermission(release: attempt.release, expectedAccepted: attempt.acceptedRelease, certExpiresAt: attempt.certificateExpiresAt, at: now)
        try verifySigner(signer, matches: attempt, at: now)
        try verifyPortalReadyForTarget(attempt: attempt, portal: portal, at: now)

        // Read bounded regular file bytes once, write immutable private snapshot, and verify snapshot.
        let stagingID = UUID()
        let immutableURL = stagingFolder.appendingPathComponent("\(stagingID.uuidString).ipa")
        let snapshotBytes: Data
        do {
            snapshotBytes = try UpdateFile.read(packageURL, maxBytes: release.manifest.artifact.size)
            try UpdateFile.write(snapshotBytes, to: immutableURL)
            _ = try UpdatePackage.inspect(immutableURL, release: release)
        } catch {
            throw BootstrapError.packageInvalid
        }

        let expectedReceipt = StagedArtifactReceipt(
            stagingID: stagingID,
            attemptID: attempt.id,
            deviceUDID: attempt.expectedDeviceUDID,
            variant: attempt.variant,
            artifactSize: release.manifest.artifact.size,
            artifactSHA256: release.manifest.artifact.sha256,
            signerTeam: attempt.signerTeam,
            certificateSerial: attempt.certificateSerial
        )

        try save { rec in
            rec.attempt?.phase = .staging(stagingID)
            rec.attempt?.stagedReceipt = nil
        }

        let returnedReceipt = try adapters.stagePackage(stagingID, immutableURL, expectedReceipt)
        guard returnedReceipt == expectedReceipt else {
            throw BootstrapError.stagedReceiptMismatch
        }

        try save { rec in
            rec.attempt?.phase = .staged(stagingID)
            rec.attempt?.stagedReceipt = returnedReceipt
        }
        return returnedReceipt
    }

    func install(signer: UpdateSigner, portal: PortalSnapshot, at now: Date, adapters: BootstrapAdapters) throws {
        guard let attempt = record.attempt,
              !attempt.installDispatched,
              case .staged(let stagingID) = attempt.phase,
              let receipt = attempt.stagedReceipt else {
            throw BootstrapError.wrongPhase
        }
        guard attempt.verifiedPairing != nil else { throw BootstrapError.pairingRequired }
        let release = try verifyPermission(release: attempt.release, expectedAccepted: attempt.acceptedRelease, certExpiresAt: attempt.certificateExpiresAt, at: now)
        try verifySigner(signer, matches: attempt, at: now)
        try verifyPortalReadyForTarget(attempt: attempt, portal: portal, at: now)

        // Verify immutable staged receipt binds this exact attempt, device, variant, signer, and artifact digest.
        let expectedReceipt = StagedArtifactReceipt(
            stagingID: stagingID,
            attemptID: attempt.id,
            deviceUDID: attempt.expectedDeviceUDID,
            variant: attempt.variant,
            artifactSize: release.manifest.artifact.size,
            artifactSHA256: release.manifest.artifact.sha256,
            signerTeam: attempt.signerTeam,
            certificateSerial: attempt.certificateSerial
        )
        guard receipt == expectedReceipt else { throw BootstrapError.stagedReceiptMismatch }

        let immutableURL = stagingFolder.appendingPathComponent("\(stagingID.uuidString).ipa")
        do {
            _ = try UpdatePackage.inspect(immutableURL, release: release)
        } catch {
            throw BootstrapError.packageInvalid
        }

        guard let boot = adapters.currentBootID(), !boot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BootstrapError.noBootSession
        }

        // Persist installDispatched = true and installBoot BEFORE dispatching the installer.
        try save { rec in
            rec.attempt?.installDispatched = true
            rec.attempt?.installBoot = boot
            rec.attempt?.recoveryReason = nil
            rec.attempt?.phase = .installing(boot: boot, answer: nil)
        }

        do {
            let answer = try adapters.installPackage(stagingID)
            try save { rec in
                rec.attempt?.phase = .installing(boot: boot, answer: answer)
            }
        } catch {
            // Leave installDispatched = true, installBoot intact, and phase = .installing(boot, answer: nil).
            throw BootstrapError.ambiguousResult
        }
    }

    /// Re-validates and attaches a corrected pairing record AFTER an install was dispatched
    /// so `confirmInstalled` can settle `.installed` without dispatching another install.
    func updatePairingAfterCorrection(
        data: Data,
        preferred: VerifiedPairingProtocol? = nil,
        verifier: PairingDeviceVerifier
    ) throws -> ValidatedPairingMetadata {
        guard let attempt = record.attempt,
              attempt.installDispatched,
              !attempt.isFinished else {
            throw BootstrapError.wrongPhase
        }
        let metadata: ValidatedPairingMetadata
        do {
            metadata = try PairingRecordValidator.validate(
                data: data,
                preferred: preferred,
                expectedUDID: attempt.expectedDeviceUDID,
                os: os,
                strictKeys: true
            )
        } catch let err as PairingValidationError {
            throw BootstrapError.pairingInvalid(err)
        }
        let proof = try verifier.verifyPairing(
            approvedBytes: data,
            metadata: metadata,
            expectedDeviceUDID: attempt.expectedDeviceUDID
        )
        guard proof.deviceAuthenticated,
              proof.minimuxerConnected,
              proof.protocolType == metadata.protocolType,
              proof.verifiedRawDigest == metadata.rawDigest,
              proof.authenticatedDeviceUDID.lowercased() == attempt.expectedDeviceUDID.lowercased() else {
            throw BootstrapError.pairingDeviceMismatch
        }
        try save { rec in
            rec.attempt?.verifiedPairing = metadata
            // Keep installDispatched, installBoot, and phase == .installing untouched.
            rec.attempt?.recoveryReason = nil
        }
        return metadata
    }

    /// Settles `.installed` only with trustworthy post-restart evidence matching the original
    /// `installBoot`, exact canonical `target` identity, `dataReady`, and exact verified pairing.
    func confirmInstalled(launch: LaunchEvidence, pairingHandoff: PairingHandoffEvidence) throws {
        guard let attempt = record.attempt,
              attempt.installDispatched,
              let installBoot = attempt.installBoot,
              case .installing(let phaseBoot, _) = attempt.phase,
              phaseBoot == installBoot,
              let expectedPairing = attempt.verifiedPairing else {
            throw BootstrapError.wrongPhase
        }

        guard launch.boot != installBoot, !launch.boot.isEmpty else {
            throw BootstrapError.evidenceDoesNotMatch
        }
        guard launch.identity == attempt.target, launch.dataReady else {
            throw BootstrapError.evidenceDoesNotMatch
        }
        guard pairingHandoff.protocolType == expectedPairing.protocolType,
              pairingHandoff.rawDigest == expectedPairing.rawDigest,
              pairingHandoff.canonicalFingerprint == expectedPairing.canonicalFingerprint,
              pairingHandoff.deviceUDID.lowercased() == attempt.expectedDeviceUDID.lowercased(),
              pairingHandoff.minimuxerConnected else {
            // Preserve phase == .installing and installBoot so pairing can be corrected without reinstalling.
            try save { rec in
                rec.attempt?.recoveryReason = .pairingMismatch
            }
            throw BootstrapError.evidenceDoesNotMatch
        }
        try save { rec in
            rec.attempt?.recoveryReason = nil
            rec.attempt?.phase = .installed
        }
    }

    /// Validates that recovery reason transitions match the actual monotonic phase and
    /// NEVER erase `installDispatched` or `installBoot`.
    func recordRecovery(_ reason: RecoveryReason) throws {
        guard let attempt = record.attempt, !attempt.isFinished else {
            throw BootstrapError.wrongPhase
        }
        if attempt.installDispatched {
            guard let boot = attempt.installBoot else { throw BootstrapError.wrongPhase }
            switch reason {
            case .installAmbiguous(let providedBoot):
                guard providedBoot == boot else { throw BootstrapError.wrongPhase }
            case .pairingMismatch, .pairingRevokedOrExpired:
                break
            case .preDispatchCancelled, .registrationNotSent, .registrationAmbiguous,
                 .certificateExpired, .publisherNotAllowed, .portalUnusable,
                 .quotaExhausted, .compatibilityBlocked:
                throw BootstrapError.wrongPhase
            }
        } else {
            switch reason {
            case .installAmbiguous:
                throw BootstrapError.wrongPhase
            case .preDispatchCancelled, .registrationNotSent, .registrationAmbiguous,
                 .pairingMismatch, .pairingRevokedOrExpired, .certificateExpired,
                 .publisherNotAllowed, .portalUnusable, .quotaExhausted, .compatibilityBlocked:
                break
            }
        }
        try save { rec in
            rec.attempt?.recoveryReason = reason
        }
    }

    private func verifyPortalReadyForTarget(attempt: Attempt, portal: PortalSnapshot, at now: Date) throws {
        let team = attempt.target.team
        let sameTeamRequests = ledger.state.requests.filter { $0.team == team }
        guard portal.isCurrent(team, at: now),
              sameTeamRequests.allSatisfy({ portal.takenAt > max($0.askedAt, $0.checkedAt ?? $0.askedAt) }) else {
            throw BootstrapError.portalUnusable
        }
        for bundle in attempt.target.bundles where !bundle.usesHostProfile {
            if openRequests.contains(where: { $0.team == team && $0.identifier.lowercased() == bundle.identifier.lowercased() }) {
                throw BootstrapError.ambiguousResult
            }
            if !portal.contains(bundle.identifier) {
                throw BootstrapError.notEnoughAppIDs
            }
        }
    }

    private func settle(_ identifier: String, team: String) throws {
        try ledger.update { st in
            st.requests.removeAll { $0.team == team && $0.identifier.lowercased() == identifier.lowercased() }
        }
        try save { rec in
            if var att = rec.attempt, att.target.team == team,
               !att.registered.contains(where: { $0.lowercased() == identifier.lowercased() }) {
                att.registered.append(identifier)
                rec.attempt = att
            }
        }
    }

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
            nextAction = "Correct and re-verify the pairing record matching this device; installed data and boot evidence are preserved."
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
}
