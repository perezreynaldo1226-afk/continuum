import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Offline coordinator for a first installation and for the repair of a copy that no
// longer opens. It runs outside Continuum: on the phone, or on a computer.
// Reuses the shared AccountLedger, UpdateRoot, UpdateTrust, UpdatePackage, UpdateFile,
// CertificatePlan, UpdateBackup, AppIDBudgetEstimator, and SigningDiagnostics.
//
// A repair keeps the team, every identifier and every App Group of the installed copy,
// as read from the authenticated device. If they cannot be read, it stops. It never
// removes an app.
//
// SAFETY: Pure state machine over injectable offline adapters. Zero network, Apple
// account, signing, packaging, or live device operations.
//
// LOCK ORDER: Callers open `AccountLedger` FIRST and `BootstrapJournal` SECOND,
// matching `UpdateJournal` so two processes cannot deadlock.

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

/// A copy of Continuum, read from the authenticated device itself.
struct DeviceCopy: Codable, Equatable {
    let variant: UpdateVariant
    let identity: CopyIdentity
    let certificate: InstalledCertificate
    /// By bundle identifier.
    let entitlements: [String: Set<String>]
    let profileExpiresAt: Date
}

/// One look at the device, through the pairing that was verified.
struct DeviceReading: Equatable {
    let udid: String
    let pairingDigest: String
    /// Of the phone, also when a computer does the work.
    let boot: String
    let osVersion: String
    let osBuild: String?
    let takenAt: Date
    /// Every page of the app list was read.
    let isComplete: Bool
    /// Every installed app and extension.
    let identifiers: Set<String>
    /// Only copies whose whole identity could be read.
    let copies: [DeviceCopy]

    func contains(_ identifier: String) -> Bool { identifiers.contains { $0.lowercased() == identifier.lowercased() } }

    func isCurrent(_ udid: String, at now: Date) -> Bool {
        let age = now.timeIntervalSince(takenAt)
        return isComplete && self.udid.lowercased() == udid.lowercased() && age >= 0 && age <= PortalSnapshot.maxAge
    }
}

/// What has to be read again before every step that changes something outside.
struct BootstrapEvidence {
    let device: DeviceReading
    let portal: PortalSnapshot
    let certificate: SigningCertificate
    let account: CertificateSnapshot
    /// Needed from staging on. They exist only once every App ID does.
    var profiles: [ProfileEvidence] = []
}

/// Read from the signed package.
struct SignedPackageReading {
    let bundles: [SignedBundle]
    let profiles: [ProfileEvidence]
}

/// Read back from the device after the upload.
struct UploadReading: Equatable {
    let deviceUDID: String
    let size: Int
    let sha256: String
}

/// Binds one signed upload to its attempt, device, certificate and verified release.
/// Built here from what was read, never taken from whoever did the work.
struct StagedArtifactReceipt: Codable, Equatable {
    let stagingID: UUID
    let attemptID: UUID
    let deviceUDID: String
    let pairingDigest: String
    let variant: UpdateVariant
    let artifactSHA256: String
    let certificate: CertificateIdentity
    let signedSize: Int
    let signedSHA256: String
}

/// The user agrees to exactly these before anything begins.
enum BootstrapConfirmation: Codable, Equatable, Hashable {
    case registers(String)
    /// On-device pairing is not possible, or not wanted.
    case usesComputer
    case experimentalPairing
    case certificate(CertificatePlan.Confirmation)
    /// Installing over a copy keeps its data, but nothing can promise that.
    case hasNoBackup
    /// Passwords and sign-ins may have to be entered again.
    case mayLoseSignIns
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
    case certificateRefused(CertificateRefusals)
    case notConfirmed
    case notSent
    case osMismatch
    case deviceUnusable
    /// A first installation never goes over an existing copy. That is a repair.
    case alreadyInstalled
    /// The copy to repair cannot be identified, or is not the same any more.
    case installationUnknown
    case backupUnusable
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
    /// Throws `AccountLedger.NotSent` only if the request certainly never left this device.
    let registerAppID: (String) throws -> Void
    /// Signs a private copy of the verified package, and writes the result to the second URL.
    let sign: (UUID, URL, URL) throws -> Void
    /// Reads the signatures and profiles of the signed package. Not the code that signed it.
    let readSigned: (URL) throws -> SignedPackageReading
    /// Uploads into a place with this name only.
    let upload: (UUID, URL) throws -> Void
    let readUpload: (UUID) throws -> UploadReading
    /// Submits the upload to the installer. The answer is kept for the log and proves nothing.
    let installPackage: (UUID) throws -> Bool?
}

final class BootstrapJournal {
    enum Phase: Codable, Equatable {
        case prepared
        case staging(UUID)
        case staged(UUID)
        /// Dispatch state is monotonic and NEVER overwritten by recoveryReason.
        case installing(boot: String, answer: Bool?)
        case installed
        /// The installer did nothing: seen on the device after a restart.
        case notInstalled
        /// The device has the expected copy, but it did not open. Only a repair can follow.
        case needsRepair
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
        let osVersion: String
        let osBuild: String?
        let certificate: CertificateIdentity
        let certificateExpiresAt: Date
        /// What the user approved, by bundle identifier.
        let entitlements: [String: Set<String>]
        let otherCopyIdentifiers: Set<String>
        /// The copy that a repair keeps, and how. Both are nil for a first installation.
        var repairs: DeviceCopy? = nil
        var repair: CertificatePlan? = nil
        var backup: BackupReceipt? = nil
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

        var isFinished: Bool { phase == .installed || phase == .notInstalled || phase == .needsRepair }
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
    /// Signing adds profiles and signatures.
    static let signingSpare = 64 * 1024 * 1024
    private let folder: URL
    private let stagingFolder: URL
    private let ledger: AccountLedger
    private let root: UpdateRoot
    private let channel: String
    private let os: OperatingSystemVersion
    private let osBuild: String?
    private let lockFD: Int32
    private var record: Record

    var attempt: Attempt? { record.attempt }
    var accepted: AcceptedRelease? { ledger.accepted }
    var keys: AcceptedKeys? { ledger.keys }
    var openRequests: [AccountLedger.Request] { ledger.openRequests }

    init(folder: URL, ledger: AccountLedger, root: UpdateRoot, channel: String, os: OperatingSystemVersion, osBuild: String?) throws {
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
        self.osBuild = osBuild
        self.lockFD = fd
        // Reconcile any crash between account.json and bootstrap-attempt.json; open requests stay.
        try keepPlan()
        clearStaged()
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

    private func keepPlan() throws {
        try ledger.keepPlan(of: .bootstrap, only: record.attempt.flatMap { $0.isFinished ? nil : $0.id })
    }

    // Every try to stage leaves two packages. Only files with a name given here, and
    // only those that no step needs any more.
    private func clearStaged() {
        var kept: UUID?
        switch record.attempt?.phase {
        case .staging(let id), .staged(let id): kept = id
        case .installing: kept = record.attempt?.stagedReceipt?.stagingID
        default: break
        }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: stagingFolder.path)) ?? [] {
            let parts = name.split(separator: ".", maxSplits: 1)
            guard parts.count == 2, parts[1] == "ipa" || parts[1] == "signed.ipa", let id = UUID(uuidString: String(parts[0])), id != kept else { continue }
            unlink(stagingFolder.appendingPathComponent(name).path)
        }
    }

    private func verifiedURL(_ id: UUID) -> URL { stagingFolder.appendingPathComponent("\(id.uuidString).ipa") }
    private func signedURL(_ id: UUID) -> URL { stagingFolder.appendingPathComponent("\(id.uuidString).signed.ipa") }

    func adopt(_ keys: PublisherKeys) throws {
        try ledger.adopt(keys)
    }

    var next: NextStep {
        guard let attempt = record.attempt else { return .none }
        if attempt.isFinished { return .none }
        if let reason = attempt.recoveryReason { return .recover(reason) }
        switch attempt.phase {
        case .prepared:
            if attempt.verifiedPairing == nil { return .acquirePairing }
            guard let id = attempt.requiredRegistrations.first(where: { !attempt.registered.contains($0) }) else {
                return .stage
            }
            return ledger.isOpen(id, attempt.target.team) ? .checkRegistration(id) : .register(id)
        case .staging:
            return .stage
        case .staged:
            return .install
        case .installing:
            return .restartAndVerify
        case .installed, .notInstalled, .needsRepair:
            return .none
        }
    }

    private func verifyPermission(release releaseData: Data, expectedAccepted: AcceptedRelease, certExpiresAt: Date, at now: Date) throws -> VerifiedRelease {
        do {
            try ledger.checkIsNotOlder(expectedAccepted)
        } catch {
            throw BootstrapError.staleRelease
        }
        guard let keyListData = ledger.keys?.file else { throw BootstrapError.publisherNotAllowed }
        let current: VerifiedRelease
        do {
            let keys = try root.verify(keyListData, accepted: ledger.keys, now: now)
            current = try UpdateTrust(publishers: keys, channel: channel).verify(releaseData, accepted: nil, os: os, now: now)
        } catch {
            throw BootstrapError.publisherNotAllowed
        }
        guard current.accepted == expectedAccepted else { throw BootstrapError.publisherNotAllowed }
        guard certExpiresAt > now else { throw BootstrapError.certificateExpired }
        return current
    }

    static func text(_ os: OperatingSystemVersion) -> String { "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)" }

    // An iOS update in between can make the chosen way, or the pairing, unusable.
    // Nothing was installed yet, so the user can start again.
    private func checkOS(_ attempt: Attempt) throws {
        guard attempt.osVersion == Self.text(os), attempt.osBuild == osBuild else { throw BootstrapError.osMismatch }
    }

    // The phone that was chosen, through the pairing that was verified, with nothing
    // installed or changed behind our back.
    private func checkDevice(_ device: DeviceReading, _ attempt: Attempt, at now: Date) throws {
        guard let pairing = attempt.verifiedPairing else { throw BootstrapError.pairingRequired }
        guard device.isCurrent(attempt.expectedDeviceUDID, at: now), device.pairingDigest == pairing.rawDigest else { throw BootstrapError.deviceUnusable }
        guard device.osVersion == attempt.osVersion, device.osBuild == attempt.osBuild else { throw BootstrapError.osMismatch }
        if let kept = attempt.repairs {
            guard Self.copy(kept.identity.hostIdentifier, on: device) == kept else { throw BootstrapError.installationUnknown }
        } else {
            guard !attempt.target.bundles.contains(where: { device.contains($0.identifier) }),
                  device.copies.allSatisfy({ copy in attempt.otherCopyIdentifiers.contains { $0.lowercased() == copy.identity.hostIdentifier?.lowercased() } }) else {
                throw BootstrapError.alreadyInstalled
            }
        }
    }

    private static func copy(_ host: String?, on device: DeviceReading) -> DeviceCopy? {
        let found = device.copies.filter { $0.identity.hostIdentifier != nil && $0.identity.hostIdentifier?.lowercased() == host?.lowercased() }
        guard found.count == 1, found[0].identity.bundles.allSatisfy({ device.contains($0.identifier) }) else { return nil }
        return found[0]
    }

    // Without a signed package, only what can be known before the App IDs exist.
    private func checkCertificate(_ evidence: BootstrapEvidence, _ attempt: Attempt, at now: Date, signed: SignedPackageReading? = nil, hasProfiles: Bool) throws {
        guard evidence.certificate.identity == attempt.certificate else { throw BootstrapError.signerMismatch }
        guard evidence.certificate.expiresAt > now, attempt.certificateExpiresAt > now else { throw BootstrapError.certificateExpired }
        var reasons: Set<CertificateRefusal>
        if hasProfiles {
            let proof = CertificateEvidence(installed: nil, certificate: evidence.certificate, account: evidence.account,
                                            profiles: signed?.profiles ?? evidence.profiles, signed: signed?.bundles ?? [])
            reasons = CertificatePlan.refusals(attempt.target, attempt.certificate, attempt.entitlements, proof, now: now, isSigned: signed != nil)
        } else {
            reasons = CertificatePlan.refusals(of: evidence.certificate, evidence.account, team: attempt.target.team, now: now)
        }
        guard reasons.isEmpty else { throw BootstrapError.certificateRefused(.init(reasons: reasons)) }
    }

    // Asked before every step that changes something outside.
    private func check(_ evidence: BootstrapEvidence, _ attempt: Attempt, at now: Date) throws {
        try checkOS(attempt)
        try checkDevice(evidence.device, attempt, at: now)
    }

    /// What `begin` would do, and what the user has to agree to.
    func preview(
        release: VerifiedRelease,
        mapping: BootstrapIdentityMapping,
        certificate: SigningCertificate,
        portal: PortalSnapshot,
        capability: BootstrapCapability,
        at now: Date
    ) throws -> (report: InstallCompatibilityReport, confirmations: Set<BootstrapConfirmation>) {
        try preview(release, InstallCompatibilityEvaluator.deriveTargetIdentity(from: release.manifest, mapping: mapping), mapping.team, nil,
                    mapping.otherCopyIdentifiers, certificate, portal, capability, at: now)
    }

    private func preview(
        _ release: VerifiedRelease, _ target: Result<CopyIdentity, TargetDerivationError>, _ team: String, _ previous: CopyIdentity?, _ others: Set<String>,
        _ certificate: SigningCertificate, _ portal: PortalSnapshot, _ capability: BootstrapCapability, at now: Date
    ) throws -> (report: InstallCompatibilityReport, confirmations: Set<BootstrapConfirmation>) {
        guard Self.text(capability.os) == Self.text(os), capability.osBuild == osBuild else { throw BootstrapError.osMismatch }
        let signer = UpdateSigner(team: certificate.team, certificateSerial: certificate.serial,
                                  hasPrivateKey: certificate.privateKeyMatch == certificate.publicKey, expiresAt: certificate.expiresAt)
        // Also leaves room for what an update of an installed copy still plans to ask for.
        let report = InstallCompatibilityEvaluator.evaluate(
            release: release, target: target, team: team, previous: previous, otherCopyIdentifiers: others,
            signer: signer, portal: portal, pendingRequests: ledger.reservations(besides: .bootstrap), capability: capability, now: now
        )
        var confirmations = Set((report.budgetEstimate?.missingIDsToRegister ?? []).map(BootstrapConfirmation.registers))
        switch report.selectedMethod {
        case .computerAssistedFallback: confirmations.insert(.usesComputer)
        case .onDeviceLoopbackPairing: confirmations.insert(.experimentalPairing)
        case .existingPairingImport: break
        }
        return (report, confirmations)
    }

    /// Step 1 of a first installation: preflight and honest method selection. No pairing is
    /// needed yet, so on-device pairing can be reached when it is qualified and wanted.
    func begin(
        release: VerifiedRelease,
        packageURL: URL,
        mapping: BootstrapIdentityMapping,
        expectedDeviceUDID: String,
        certificate: SigningCertificate,
        account: CertificateSnapshot,
        portal: PortalSnapshot,
        capability: BootstrapCapability,
        confirmed: Set<BootstrapConfirmation>,
        at now: Date
    ) throws -> InstallCompatibilityReport {
        try checkIsFree()
        let (report, needed) = try preview(release: release, mapping: mapping, certificate: certificate, portal: portal, capability: capability, at: now)
        let target = try accept(report)
        guard confirmed == needed else { throw BootstrapError.notConfirmed }
        let reasons = CertificatePlan.refusals(of: certificate, account, team: target.team, now: now)
        guard reasons.isEmpty else { throw BootstrapError.certificateRefused(.init(reasons: reasons)) }
        var entitlements: [String: Set<String>] = [:]
        for bundle in target.bundles {
            guard let allowed = mapping.entitlements[bundle.role], !allowed.isEmpty else { throw BootstrapError.compatibilityRefused }
            entitlements[bundle.identifier] = allowed
        }
        try start(release, packageURL, expectedDeviceUDID, certificate, report, target, entitlements, mapping.otherCopyIdentifiers, at: now)
        return report
    }

    /// The way back for a copy that no longer opens. Everything that has to stay the same
    /// comes from the device, not from the user or an old record.
    func previewRepair(
        release: VerifiedRelease,
        hostIdentifier: String,
        device: DeviceReading,
        certificate: SigningCertificate,
        account: CertificateSnapshot,
        portal: PortalSnapshot,
        capability: BootstrapCapability,
        backup: URL?,
        at now: Date
    ) throws -> (report: InstallCompatibilityReport, confirmations: Set<BootstrapConfirmation>) {
        let (_, _, _, report, confirmations) = try planRepair(release, hostIdentifier, device, certificate, account, portal, capability, backup, at: now)
        return (report, confirmations)
    }

    private func planRepair(
        _ release: VerifiedRelease, _ host: String, _ device: DeviceReading, _ certificate: SigningCertificate, _ account: CertificateSnapshot,
        _ portal: PortalSnapshot, _ capability: BootstrapCapability, _ backup: URL?, at now: Date
    ) throws -> (DeviceCopy, CertificatePlan, BackupReceipt?, InstallCompatibilityReport, Set<BootstrapConfirmation>) {
        guard device.isCurrent(device.udid, at: now), !device.udid.isEmpty else { throw BootstrapError.deviceUnusable }
        guard device.osVersion == Self.text(os), device.osBuild == osBuild else { throw BootstrapError.osMismatch }
        guard let copy = Self.copy(host, on: device) else { throw BootstrapError.installationUnknown }
        let others = Set(device.copies.filter { $0 != copy }.compactMap(\.identity.hostIdentifier))
        let installed = InstalledCopy(variant: copy.variant, identity: copy.identity, certificateSerial: copy.certificate.identity.serial, otherCopies: others)
        let plan: CertificatePlan
        do {
            plan = try CertificatePlan.makeRepair(release: release, installed: installed, installedCertificate: copy.certificate, entitlements: copy.entitlements,
                                                  certificate: certificate, account: account, portal: portal, now: now)
        } catch let error as CertificateRefusals { throw BootstrapError.certificateRefused(error) }
        var receipt: BackupReceipt?
        if let backup {
            guard let found = try? UpdateBackup.verify(backup).receipt, found.owner.team == copy.identity.team,
                  found.owner.hostIdentifier == copy.identity.hostIdentifier else { throw BootstrapError.backupUnusable }
            receipt = found
        }
        var (report, confirmations) = try preview(release, .success(plan.update.target), copy.identity.team, copy.identity, others, certificate, portal, capability, at: now)
        confirmations.formUnion(plan.confirmations.map { confirmation in
            if case .registers(let name) = confirmation { return .registers(name) }
            return .certificate(confirmation)
        })
        confirmations.insert(.mayLoseSignIns)
        if receipt == nil { confirmations.insert(.hasNoBackup) }
        return (copy, plan, receipt, report, confirmations)
    }

    func beginRepair(
        release: VerifiedRelease,
        packageURL: URL,
        hostIdentifier: String,
        device: DeviceReading,
        certificate: SigningCertificate,
        account: CertificateSnapshot,
        portal: PortalSnapshot,
        capability: BootstrapCapability,
        backup: URL?,
        confirmed: Set<BootstrapConfirmation>,
        at now: Date
    ) throws -> InstallCompatibilityReport {
        try checkIsFree()
        let (copy, plan, receipt, report, needed) = try planRepair(release, hostIdentifier, device, certificate, account, portal, capability, backup, at: now)
        let target = try accept(report)
        guard confirmed == needed else { throw BootstrapError.notConfirmed }
        let others = Set(device.copies.filter { $0 != copy }.compactMap(\.identity.hostIdentifier))
        try start(release, packageURL, device.udid, certificate, report, target, copy.entitlements, others, repairs: copy, plan, receipt, at: now)
        return report
    }

    private func checkIsFree() throws {
        if let current = record.attempt, !current.isFinished { throw BootstrapError.activeAttempt }
    }

    private func accept(_ report: InstallCompatibilityReport) throws -> CopyIdentity {
        if case .incompatible = report.status { throw BootstrapError.compatibilityRefused }
        guard let target = report.derivedTarget, report.budgetEstimate != nil else { throw BootstrapError.compatibilityRefused }
        return target
    }

    private func start(
        _ release: VerifiedRelease, _ packageURL: URL, _ udid: String, _ certificate: SigningCertificate, _ report: InstallCompatibilityReport,
        _ target: CopyIdentity, _ entitlements: [String: Set<String>], _ others: Set<String>,
        repairs copy: DeviceCopy? = nil, _ repair: CertificatePlan? = nil, _ backup: BackupReceipt? = nil, at now: Date
    ) throws {
        let cleanUDID = udid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUDID.isEmpty else { throw BootstrapError.compatibilityRefused }
        _ = try verifyPermission(release: release.file, expectedAccepted: release.accepted, certExpiresAt: certificate.expiresAt, at: now)
        // The archive itself against the signed manifest, before anything is planned.
        do { _ = try UpdatePackage.inspect(packageURL, release: release) } catch { throw BootstrapError.packageInvalid }
        let id = UUID(), missing = report.budgetEstimate?.missingIDsToRegister ?? []
        do {
            try ledger.begin(.bootstrap, id, release.accepted, team: target.team, identifiers: missing)
        } catch UpdateJournalError.staleRelease {
            throw BootstrapError.staleRelease
        } catch {
            throw BootstrapError.unreadable
        }
        try save { rec in
            rec.attempt = Attempt(
                id: id,
                method: report.selectedMethod,
                release: release.file,
                acceptedRelease: release.accepted,
                variant: release.manifest.variant,
                target: target,
                expectedDeviceUDID: cleanUDID,
                osVersion: Self.text(os),
                osBuild: osBuild,
                certificate: certificate.identity,
                certificateExpiresAt: certificate.expiresAt,
                entitlements: entitlements,
                otherCopyIdentifiers: others,
                repairs: copy,
                repair: repair,
                backup: backup,
                verifiedPairing: nil,
                stagedReceipt: nil,
                requiredRegistrations: missing
            )
        }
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
        try checkOS(attempt)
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
    /// Releases `.bootstrap`'s planned App IDs while preserving open `.unknown` requests in `AccountLedger`.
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
            try keepPlan()
            clearStaged()
        case .installing, .installed, .notInstalled, .needsRepair:
            throw BootstrapError.wrongPhase
        }
    }

    /// Goes on after the user dealt with what `recordRecovery` noted, if it is really gone.
    /// Nothing is sent, and what was installed or asked for is not forgotten.
    func continueAfterRecovery(_ evidence: BootstrapEvidence, at now: Date) throws {
        guard let attempt = record.attempt, !attempt.isFinished, !attempt.installDispatched, attempt.recoveryReason != nil else { throw BootstrapError.wrongPhase }
        _ = try verifyPermission(release: attempt.release, expectedAccepted: attempt.acceptedRelease, certExpiresAt: attempt.certificateExpiresAt, at: now)
        try check(evidence, attempt, at: now)
        try checkCertificate(evidence, attempt, at: now, hasProfiles: false)
        guard evidence.portal.isCurrent(attempt.target.team, at: now) else { throw BootstrapError.portalUnusable }
        try save { $0.attempt?.recoveryReason = nil }
    }

    func registerNext(_ evidence: BootstrapEvidence, at now: Date, adapters: BootstrapAdapters) throws {
        guard let attempt = record.attempt, attempt.phase == .prepared, !attempt.installDispatched else {
            throw BootstrapError.wrongPhase
        }
        guard attempt.verifiedPairing != nil else { throw BootstrapError.pairingRequired }
        guard case .register(let identifier) = next else { throw BootstrapError.wrongPhase }
        do {
            _ = try verifyPermission(release: attempt.release, expectedAccepted: attempt.acceptedRelease, certExpiresAt: attempt.certificateExpiresAt, at: now)
            try check(evidence, attempt, at: now)
            try checkCertificate(evidence, attempt, at: now, hasProfiles: false)
        } catch let err as BootstrapError {
            if err == .certificateExpired { try? recordRecovery(.certificateExpired) }
            if err == .publisherNotAllowed { try? recordRecovery(.publisherNotAllowed) }
            throw err
        }

        let team = attempt.target.team
        let wanted = attempt.requiredRegistrations.filter { !attempt.registered.contains($0) }
        do {
            let alreadyExists = try ledger.register(
                identifier,
                for: .bootstrap,
                attempt.id,
                team: team,
                wanted: wanted,
                at: now,
                evidence.portal,
                adapters.registerAppID
            )
            if alreadyExists {
                try settle([identifier], team: team)
            }
        } catch is AccountLedger.NotSent {
            throw BootstrapError.notSent
        } catch UpdateJournalError.portalUnusable {
            throw BootstrapError.portalUnusable
        } catch UpdateJournalError.notEnoughAppIDs {
            throw BootstrapError.notEnoughAppIDs
        } catch UpdateJournalError.staleRelease {
            throw BootstrapError.staleRelease
        } catch UpdateJournalError.wrongStep {
            throw BootstrapError.wrongPhase
        } catch {
            throw BootstrapError.ambiguousResult
        }
    }

    func checkRegistrations(portal: PortalSnapshot, at now: Date) throws -> [String] {
        let found: [String]
        do {
            found = try ledger.checkRequests(portal, at: now)
        } catch UpdateJournalError.wrongStep {
            throw BootstrapError.wrongPhase
        } catch UpdateJournalError.portalUnusable {
            throw BootstrapError.portalUnusable
        } catch {
            throw BootstrapError.unreadable
        }
        try settle(found, team: portal.team)
        return found
    }

    /// Copies the verified package, signs and uploads it under a name of its own, and reads
    /// everything back. The installed app is not touched, so this can fail and be repeated.
    @discardableResult
    func stage(packageURL: URL, _ evidence: BootstrapEvidence, at now: Date, adapters: BootstrapAdapters) throws -> StagedArtifactReceipt {
        guard let attempt = record.attempt, !attempt.installDispatched else { throw BootstrapError.wrongPhase }
        guard attempt.verifiedPairing != nil else { throw BootstrapError.pairingRequired }
        guard case .stage = next else { throw BootstrapError.wrongPhase }

        let release = try verifyPermission(release: attempt.release, expectedAccepted: attempt.acceptedRelease, certExpiresAt: attempt.certificateExpiresAt, at: now)
        try check(evidence, attempt, at: now)
        try checkCertificate(evidence, attempt, at: now, hasProfiles: true)
        try verifyPortalReadyForTarget(attempt: attempt, portal: evidence.portal, at: now)

        let stagingID = UUID()
        try save { rec in
            rec.attempt?.phase = .staging(stagingID)
            rec.attempt?.stagedReceipt = nil
        }
        clearStaged()
        do {
            try UpdateFile.write(UpdateFile.read(packageURL, maxBytes: release.manifest.artifact.size), to: verifiedURL(stagingID))
            _ = try UpdatePackage.inspect(verifiedURL(stagingID), release: release)
        } catch {
            throw BootstrapError.packageInvalid
        }
        try adapters.sign(stagingID, verifiedURL(stagingID), signedURL(stagingID))
        let signed = try readSigned(stagingID, evidence, attempt, release, at: now, adapters)
        try adapters.upload(stagingID, signedURL(stagingID))
        guard try adapters.readUpload(stagingID) == signed else { throw BootstrapError.stagedReceiptMismatch }

        let receipt = Self.receipt(stagingID, attempt, release, signed)
        try save { rec in
            rec.attempt?.phase = .staged(stagingID)
            rec.attempt?.stagedReceipt = receipt
        }
        return receipt
    }

    private static func receipt(_ stagingID: UUID, _ attempt: Attempt, _ release: VerifiedRelease, _ signed: UploadReading) -> StagedArtifactReceipt {
        StagedArtifactReceipt(
            stagingID: stagingID, attemptID: attempt.id, deviceUDID: attempt.expectedDeviceUDID, pairingDigest: attempt.verifiedPairing?.rawDigest ?? "",
            variant: attempt.variant, artifactSHA256: release.manifest.artifact.sha256, certificate: attempt.certificate,
            signedSize: signed.size, signedSHA256: signed.sha256
        )
    }

    // The signed package, checked bundle by bundle, and what the device has to show for it.
    // It must be the same file before and after its signatures were read.
    private func readSigned(_ stagingID: UUID, _ evidence: BootstrapEvidence, _ attempt: Attempt, _ release: VerifiedRelease, at now: Date,
                            _ adapters: BootstrapAdapters) throws -> UploadReading {
        func digest() throws -> UploadReading {
            guard let data = try? UpdateFile.read(signedURL(stagingID), maxBytes: release.manifest.artifact.size + Self.signingSpare), !data.isEmpty else {
                throw BootstrapError.packageInvalid
            }
            return UploadReading(deviceUDID: attempt.expectedDeviceUDID, size: data.count, sha256: updateHex(SHA256.hash(data: data)))
        }
        let found = try digest()
        try checkCertificate(evidence, attempt, at: now, signed: adapters.readSigned(signedURL(stagingID)), hasProfiles: true)
        guard try digest() == found else { throw BootstrapError.packageInvalid }
        return found
    }

    func install(_ evidence: BootstrapEvidence, at now: Date, adapters: BootstrapAdapters) throws {
        guard let attempt = record.attempt,
              !attempt.installDispatched, attempt.recoveryReason == nil,
              case .staged(let stagingID) = attempt.phase,
              let receipt = attempt.stagedReceipt else {
            throw BootstrapError.wrongPhase
        }
        guard attempt.verifiedPairing != nil else { throw BootstrapError.pairingRequired }
        let release = try verifyPermission(release: attempt.release, expectedAccepted: attempt.acceptedRelease, certExpiresAt: attempt.certificateExpiresAt, at: now)
        try check(evidence, attempt, at: now)
        try verifyPortalReadyForTarget(attempt: attempt, portal: evidence.portal, at: now)
        let signed = try readSigned(stagingID, evidence, attempt, release, at: now, adapters)
        guard receipt == Self.receipt(stagingID, attempt, release, signed), try adapters.readUpload(stagingID) == signed else { throw BootstrapError.stagedReceiptMismatch }
        let boot = evidence.device.boot
        guard !boot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BootstrapError.noBootSession }

        // On disk before the installer is asked, and never cleared.
        try save { rec in
            rec.attempt?.installDispatched = true
            rec.attempt?.installBoot = boot
            rec.attempt?.phase = .installing(boot: boot, answer: nil)
        }
        do {
            let answer = try adapters.installPackage(stagingID)
            try save { rec in
                rec.attempt?.phase = .installing(boot: boot, answer: answer)
            }
        } catch {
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

    /// Settles `.installed` only when, after a restart, the device shows the expected copy and
    /// certificate, the copy itself opened with its data, and it can use the pairing.
    func confirmInstalled(launch: LaunchEvidence, device: DeviceReading, pairingHandoff: PairingHandoffEvidence, at now: Date) throws {
        guard let attempt = record.attempt,
              attempt.installDispatched, !attempt.isFinished,
              let installBoot = attempt.installBoot,
              let expectedPairing = attempt.verifiedPairing else {
            throw BootstrapError.wrongPhase
        }
        guard launch.boot != installBoot, !launch.boot.isEmpty, launch.identity == attempt.target, launch.certificate == attempt.certificate, launch.dataReady else {
            throw BootstrapError.evidenceDoesNotMatch
        }
        guard device.boot == launch.boot, Self.hasTarget(device, attempt, at: now) else { throw BootstrapError.evidenceDoesNotMatch }
        guard pairingHandoff.protocolType == expectedPairing.protocolType,
              pairingHandoff.rawDigest == expectedPairing.rawDigest,
              pairingHandoff.canonicalFingerprint == expectedPairing.canonicalFingerprint,
              pairingHandoff.deviceUDID.lowercased() == attempt.expectedDeviceUDID.lowercased(),
              pairingHandoff.minimuxerConnected else {
            // The pairing can be corrected without installing again.
            try save { rec in
                rec.attempt?.recoveryReason = .pairingMismatch
            }
            throw BootstrapError.evidenceDoesNotMatch
        }
        try finish(.installed)
    }

    private static func hasTarget(_ device: DeviceReading, _ attempt: Attempt, at now: Date) -> Bool {
        guard device.isCurrent(attempt.expectedDeviceUDID, at: now), let copy = copy(attempt.target.hostIdentifier, on: device) else { return false }
        return copy.identity == attempt.target && copy.variant == attempt.variant && copy.certificate.identity == attempt.certificate && copy.profileExpiresAt > now
            // The same release and certificate look the same before and after a repair.
            && (attempt.repairs.map { copy.profileExpiresAt > $0.profileExpiresAt } ?? true)
    }

    /// The installer did its work, but the copy does not open or cannot read its data. The
    /// attempt ends without success, so that a repair of what is there now can begin.
    func confirmNeedsRepair(device: DeviceReading, at now: Date) throws {
        guard let attempt = record.attempt, attempt.installDispatched, !attempt.isFinished, let boot = attempt.installBoot else { throw BootstrapError.wrongPhase }
        guard !device.boot.isEmpty, device.boot != boot, Self.hasTarget(device, attempt, at: now) else { throw BootstrapError.evidenceDoesNotMatch }
        try finish(.needsRepair)
    }

    /// Settles an installation that never happened, so that it can be tried again. The
    /// installer may still be working until the phone restarts, so one look before that
    /// proves nothing.
    func confirmNotInstalled(device: DeviceReading, at now: Date) throws {
        guard let attempt = record.attempt, attempt.installDispatched, !attempt.isFinished, let boot = attempt.installBoot else { throw BootstrapError.wrongPhase }
        guard device.isCurrent(attempt.expectedDeviceUDID, at: now), !device.boot.isEmpty, device.boot != boot else { throw BootstrapError.evidenceDoesNotMatch }
        if let kept = attempt.repairs {
            guard Self.copy(kept.identity.hostIdentifier, on: device) == kept else { throw BootstrapError.evidenceDoesNotMatch }
        } else {
            guard !attempt.target.bundles.contains(where: { device.contains($0.identifier) }) else { throw BootstrapError.evidenceDoesNotMatch }
        }
        try finish(.notInstalled)
    }

    private func finish(_ phase: Phase) throws {
        try save { rec in
            rec.attempt?.recoveryReason = nil
            rec.attempt?.phase = phase
        }
        try keepPlan()
        clearStaged()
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
        let sameTeamOpen = ledger.openRequests.filter { $0.team == team }
        guard portal.isCurrent(team, at: now),
              sameTeamOpen.allSatisfy({ portal.takenAt > max($0.askedAt, $0.checkedAt ?? $0.askedAt) }) else {
            throw BootstrapError.portalUnusable
        }
        for bundle in attempt.target.bundles where !bundle.usesHostProfile {
            if ledger.isOpen(bundle.identifier, team) {
                throw BootstrapError.ambiguousResult
            }
            if !portal.contains(bundle.identifier) {
                throw BootstrapError.notEnoughAppIDs
            }
        }
    }

    private func settle(_ identifiers: [String], team: String) throws {
        guard let attempt = record.attempt, attempt.target.team == team else { return }
        let planned = attempt.requiredRegistrations.filter { name in
            !attempt.registered.contains(name) && identifiers.contains { $0.lowercased() == name.lowercased() }
        }
        if !planned.isEmpty {
            try save { rec in
                rec.attempt?.registered += planned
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
