import ContinuumCore
import CryptoKit
import Foundation

/// The initial local self-update test is deliberately restricted to Sentinel.
/// Directory fingerprints use LocalBundleFingerprint.scheme, not raw IPA bytes.
/// The signer supplies the plan, original IPA digest, exact staged bundle digest,
/// the signed executable/profile hashes, and existing identity reference.
public struct LocalFixtureCandidate: Sendable {
    public let plan: InstallPlan
    public let app: URL
    public let executableSHA256: String
    public let profileSHA256: String

    public init(plan: InstallPlan, app: URL, executableSHA256: String, profileSHA256: String) {
        self.plan = plan
        self.app = app
        self.executableSHA256 = executableSHA256
        self.profileSHA256 = profileSHA256
    }
}

/// A separate adapter must verify the actual signed bundle, signature, profile,
/// device membership and identity before returning. It verifies Sentinel 1.2/build 3
/// and exact candidate hashes; a mock is NOT real proof.
public protocol LocalFixtureSignatureVerifier: Sendable {
    func verify(_ candidate: LocalFixtureCandidate) async throws
}

/// Only the authenticated paired-device adapter may produce this observation.
/// The adapter must not infer authentication from VPN/interface presence alone.
public struct LocalFixtureTarget: Equatable, Sendable {
    public let device: DeviceRecord.ID
    public let identifier: String
    public let version: String
    public let build: String

    public init(device: DeviceRecord.ID, identifier: String, version: String, build: String) {
        self.device = device
        self.identifier = identifier
        self.version = version
        self.build = build
    }
}

/// The driver owns the paired session; it must reauthenticate the same target
/// at dispatch, never fall back to another device, delete, or automatically retry.
/// A returned command status does not constitute installation evidence.
public protocol LocalFixtureTransport: Sendable {
    func probe(device: DeviceRecord.ID, identifier: String) async throws -> LocalFixtureTarget
    func dispatch(app: URL, target: LocalFixtureTarget) async throws
}

/// Controlled app self-report (same fields as the existing Sentinel fixture).
/// Not general platform attestation. Read only the current fixture's own evidence.
public struct LocalFixtureEvidence: Codable, Equatable, Sendable {
    public let schema: Int
    public let identifier: String
    public let version: String
    public let build: String
    public let executableSHA256: String
    public let profileSHA256: String
    public let token: String
    public let opens: Int

    public init(schema: Int = 1, identifier: String, version: String, build: String,
                executableSHA256: String, profileSHA256: String, token: String, opens: Int) {
        self.schema = schema
        self.identifier = identifier
        self.version = version
        self.build = build
        self.executableSHA256 = executableSHA256
        self.profileSHA256 = profileSHA256
        self.token = token
        self.opens = opens
    }

    var valid: Bool {
        schema == 1 && UUID(uuidString: token) != nil && opens > 0 &&
        LocalFixtureInstall.isHash(executableSHA256) && LocalFixtureInstall.isHash(profileSHA256)
    }
}

public protocol LocalFixtureEvidenceReader: Sendable {
    func read() async throws -> LocalFixtureEvidence
}

public struct LocalFixtureReview: Sendable {
    public let identifier: String
    public let before: LocalFixtureEvidence
    public let target: LocalFixtureTarget
    public let fingerprint: PackageDigest
    public let reviewedAt: Date
    let candidate: LocalFixtureCandidate
    let nonce: UUID
}

/// Only a request with exact fixture proof becomes confirmed; a transport
/// success alone remains unknown. The fixture target and catalog are not mutated.
public actor LocalFixtureInstall {
    private let staging: URL
    private let journal: LocalFixtureInstallJournal
    private let verifier: any LocalFixtureSignatureVerifier
    private let transport: any LocalFixtureTransport
    private let reader: any LocalFixtureEvidenceReader
    private var activeReview: UUID?
    private var busy = false

    public init(staging: URL, journalDirectory: URL, verifier: any LocalFixtureSignatureVerifier,
                transport: any LocalFixtureTransport, reader: any LocalFixtureEvidenceReader) {
        self.staging = staging
        self.journal = LocalFixtureInstallJournal(parent: journalDirectory)
        self.verifier = verifier
        self.transport = transport
        self.reader = reader
    }

    /// User-initiated review. No mutation or installation is performed.
    public func review(_ candidate: LocalFixtureCandidate, now: Date = Date()) async throws -> LocalFixtureReview {
        guard !busy else { throw Self.refuse("A local fixture check is already running.") }
        busy = true
        activeReview = nil
        defer { busy = false }
        let (identifier, fingerprint) = try validate(candidate, now: now)
        try journal.requireUnused(device: candidate.plan.device, identifier: identifier)
        try await verifier.verify(candidate)
        let target = try await transport.probe(device: candidate.plan.device, identifier: identifier)
        let before = try await reader.read()
        guard target.device == candidate.plan.device, target.identifier == identifier,
              target.version == "1.1", target.build == "2",
              before.valid, before.identifier == identifier, before.version == target.version,
              before.build == target.build, before.profileSHA256 == candidate.profileSHA256 else {
            throw Self.refuse("The selected device does not report the expected Sentinel 1.1 and profile.")
        }
        let nonce = UUID()
        activeReview = nonce
        return LocalFixtureReview(identifier: identifier, before: before, target: target,
                                  fingerprint: fingerprint, reviewedAt: now, candidate: candidate, nonce: nonce)
    }

    /// Called only after explicit confirmation in the fixture UI. A reservation
    /// survives process replacement during self-update and prevents blind retries.
    /// No command outcome, including a return without error, is a success receipt.
    public func dispatch(_ reviewed: LocalFixtureReview, ownerConfirmed: Bool, now: Date = Date()) async throws -> InstallReceipt {
        guard !busy, ownerConfirmed, activeReview == reviewed.nonce,
              now.timeIntervalSince(reviewed.reviewedAt) >= 0,
              now.timeIntervalSince(reviewed.reviewedAt) <= 120 else {
            throw Self.refuse("Review and explicitly confirm the local fixture update again.")
        }
        busy = true
        activeReview = nil
        defer { busy = false }
        let candidate = reviewed.candidate
        let (identifier, fingerprint) = try validate(candidate, now: now)
        guard identifier == reviewed.identifier, fingerprint == reviewed.fingerprint else {
            throw Self.refuse("The signed fixture changed after review.")
        }
        try journal.requireUnused(device: candidate.plan.device, identifier: identifier)
        try await verifier.verify(candidate)
        let target = try await transport.probe(device: candidate.plan.device, identifier: identifier)
        let before = try await reader.read()
        guard target == reviewed.target, before == reviewed.before else {
            throw Self.refuse("The target or fixture data changed after review.")
        }
        // Recompute after asynchronous checks. The staging directory belongs only
        // to this app and must remain exclusively owned through dispatch.
        guard try LocalBundleFingerprint.read(app: candidate.app, in: staging) == fingerprint else {
            throw Self.refuse("The staged fixture changed before dispatch.")
        }
        let intent = LocalFixtureIntent(plan: candidate.plan.id, device: target.device, identifier: identifier,
            fingerprint: fingerprint, executableSHA256: candidate.executableSHA256,
            profileSHA256: candidate.profileSHA256, before: before, recordedAt: now)
        try journal.reserve(intent)
        do { try await transport.dispatch(app: candidate.app, target: target) }
        catch { /* The device may have received the command. Reconcile; do not retry. */ }
        return InstallReceipt(plan: intent.plan, completedAt: Date(), sent: fingerprint, readBack: [], outcome: .unknown)
    }

    /// Can be called after the host has restarted or replaced itself. No
    /// dispatch. The readback is controlled Sentinel evidence, not an OS-wide
    /// installed-signature or expiry attestation; leave profileExpiry unset.
    public func reconcile(device: DeviceRecord.ID, identifier: String, now: Date = Date()) async throws -> InstallReceipt {
        guard !busy else { throw Self.refuse("A local fixture check is already running.") }
        busy = true
        defer { busy = false }
        let intent = try journal.read(device: device, identifier: identifier)
        let target = try await transport.probe(device: device, identifier: identifier)
        let after = try await reader.read()
        guard target.device == device, target.identifier == identifier,
              target.version == "1.2", target.build == "3",
              after.valid, after.identifier == identifier, after.version == target.version, after.build == target.build,
              after.executableSHA256 == intent.executableSHA256, after.profileSHA256 == intent.profileSHA256,
              after.token == intent.before.token, after.opens > intent.before.opens else {
            throw Self.refuse("Fixture installation or data continuity is not confirmed. Do not retry.")
        }
        return InstallReceipt(plan: intent.plan, completedAt: now, sent: intent.fingerprint,
                              readBack: [identifier], outcome: .confirmed)
    }

    private func validate(_ candidate: LocalFixtureCandidate, now: Date) throws -> (String, PackageDigest) {
        let plan = candidate.plan
        guard plan.schema == ContractVersion.current, plan.mode == .native, plan.transport == .local,
              plan.replacesExisting, !plan.device.value.isEmpty, plan.parts.count == 1,
              let part = plan.parts.first, part.path.isEmpty,
              part.originalIdentifier == "org.continuum.next.sentinel",
              let identity = plan.identity, !identity.team.isEmpty, !identity.certificateSerial.isEmpty,
              identity.expiresAt > now, identity.expiresAt.timeIntervalSinceReferenceDate.isFinite,
              part.installedIdentifier == part.originalIdentifier + "." + identity.team,
              let profile = part.profile, profile.team == identity.team,
              profile.applicationIdentifier == identity.team + "." + part.installedIdentifier,
              profile.expiresAt > now, profile.expiresAt.timeIntervalSinceReferenceDate.isFinite,
              profile.deviceCount > 0,
              profile.certificateSerials.contains(where: { $0.caseInsensitiveCompare(identity.certificateSerial) == .orderedSame }),
              plan.source.size > 0, Self.isHash(plan.source.sha256),
              let expected = plan.signedPackage, expected.size > 0, Self.isHash(expected.sha256),
              Self.isHash(candidate.executableSHA256), Self.isHash(candidate.profileSHA256) else {
            throw Self.refuse("The plan is not the one-part local Sentinel update with matching identity and profile.")
        }
        let actual = try LocalBundleFingerprint.read(app: candidate.app, in: staging)
        guard actual == expected else { throw Self.refuse("The local signed bundle no longer matches its fingerprint.") }
        let plistBytes = try Self.boundedRead(candidate.app.appendingPathComponent("Info.plist"), maximum: 64 * 1024)
        let info = try PropertyListSerialization.propertyList(from: plistBytes, format: nil) as? [String: Any]
        guard info?["CFBundleIdentifier"] as? String == part.installedIdentifier,
              info?["CFBundleShortVersionString"] as? String == "1.2",
              info?["CFBundleVersion"] as? String == "3",
              let executable = info?["CFBundleExecutable"] as? String,
              !executable.isEmpty, executable != ".", executable != "..",
              !executable.contains("/"), !executable.contains("\\"), !executable.contains("\0") else {
            throw Self.refuse("The staged Sentinel's identifier, version or executable does not match the update.")
        }
        let program = try Self.boundedRead(candidate.app.appendingPathComponent(executable), maximum: 64 * 1024 * 1024)
        let profileBytes = try Self.boundedRead(candidate.app.appendingPathComponent("embedded.mobileprovision"), maximum: 4 * 1024 * 1024)
        guard Self.digest(program) == candidate.executableSHA256,
              Self.digest(profileBytes) == candidate.profileSHA256 else {
            throw Self.refuse("The staged executable or profile bytes changed.")
        }
        return (part.installedIdentifier, actual)
    }

    private static func boundedRead(_ url: URL, maximum: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: min(64 * 1024, maximum + 1 - data.count)), !chunk.isEmpty {
            guard chunk.count <= maximum - data.count else { throw refuse("The signed fixture exceeds its size limit.") }
            data.append(chunk)
        }
        guard !data.isEmpty else { throw refuse("The signed fixture contains an invalid file.") }
        return data
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func isHash(_ string: String) -> Bool {
        string.utf8.count == 64 && string.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func refuse(_ message: String) -> EngineError { EngineError(.connect, .needsOwner, message) }
}
