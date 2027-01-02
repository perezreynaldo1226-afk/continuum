#if os(macOS)
import ContinuumCore
import ConnectEngine
import CryptoKit
import Darwin
import Foundation

// Only Continuum's disposable fixture reports these fields. They are app self-report,
// not an independent platform attestation or arbitrary app inventory.
public struct SentinelEvidence: Codable, Equatable, Sendable {
    public let schema: Int
    public let identifier: String
    public let version: String
    public let build: String
    public let executableSHA256: String
    public let profileSHA256: String
    public let token: String
    public let opens: Int

    public func retainsData(from older: SentinelEvidence) -> Bool {
        schema == 1 && older.schema == 1 && identifier == older.identifier &&
        UUID(uuidString: token) != nil && token == older.token && older.opens > 0 && opens > older.opens
    }
}

struct SentinelTrialArtifact: Codable, Equatable, Sendable {
    let source: PackageDigest
    let signed: PackageDigest
    let identifier: String
    let version: String
    let build: String
    let executableSHA256: String
    let profileSHA256: String
    let profileExpiry: Date
    let certificateExpiry: Date
    var effectiveExpiry: Date { min(profileExpiry, certificateExpiry) }
    let identity: String
    let team: String
    let entitlementSHA256: String

    func matches(_ evidence: SentinelEvidence) -> Bool {
        evidence.schema == 1 && evidence.identifier == identifier &&
        evidence.version == version && evidence.build == build &&
        evidence.executableSHA256 == executableSHA256 && evidence.profileSHA256 == profileSHA256 &&
        UUID(uuidString: evidence.token) != nil && evidence.opens > 0
    }

    func permitsRenewal(to newer: SentinelTrialArtifact, now: Date) -> Bool {
        source == newer.source && identifier == newer.identifier && version == newer.version &&
        build == newer.build && identity == newer.identity && team == newer.team &&
        entitlementSHA256 == newer.entitlementSHA256 && profileSHA256 != newer.profileSHA256 &&
        signed != newer.signed && profileExpiry.timeIntervalSinceReferenceDate.isFinite &&
        newer.profileExpiry.timeIntervalSinceReferenceDate.isFinite &&
        certificateExpiry.timeIntervalSinceReferenceDate.isFinite && certificateExpiry == newer.certificateExpiry &&
        newer.profileExpiry > profileExpiry && newer.effectiveExpiry > effectiveExpiry && newer.effectiveExpiry > now
    }
}

/// Exact local inputs exercised by the offline fixture lab. Not production publisher trust.
public struct MacFixtureUpdateInputs: Codable, Equatable, Sendable {
    public let original: PackageDigest
    public let candidate: PackageDigest
    public init(original: PackageDigest, candidate: PackageDigest) {
        self.original = original
        self.candidate = candidate
    }
}

extension SentinelTrialArtifact {
    func permitsUpdate(to newer: SentinelTrialArtifact, inputs: MacFixtureUpdateInputs, now: Date) -> Bool {
        source == inputs.original && newer.source == inputs.candidate && source != newer.source &&
        version == "1.0" && build == "1" && newer.version == "1.1" && newer.build == "2" &&
        identifier == newer.identifier && identity == newer.identity && team == newer.team &&
        entitlementSHA256 == newer.entitlementSHA256 && signed != newer.signed &&
        profileSHA256 == newer.profileSHA256 && profileExpiry == newer.profileExpiry &&
        certificateExpiry == newer.certificateExpiry && effectiveExpiry > now &&
        profileExpiry.timeIntervalSinceReferenceDate.isFinite &&
        certificateExpiry.timeIntervalSinceReferenceDate.isFinite
    }
}

struct SentinelTrialRecord: Codable, Equatable, Sendable {
    let artifact: SentinelTrialArtifact
    let baseline: SentinelEvidence?
    let recordedAt: Date
    // Absent in existing fresh and renewal records; preserve their decoding and rules.
    let updateInputs: MacFixtureUpdateInputs?

    init(artifact: SentinelTrialArtifact, baseline: SentinelEvidence?, recordedAt: Date,
         updateInputs: MacFixtureUpdateInputs? = nil) {
        self.artifact = artifact
        self.baseline = baseline
        self.recordedAt = recordedAt
        self.updateInputs = updateInputs
    }

    func follows(_ prior: SentinelTrialRecord) -> Bool {
        guard let baseline, prior.artifact.matches(baseline) else { return false }
        if let updateInputs {
            return prior.artifact.permitsUpdate(to: artifact, inputs: updateInputs, now: recordedAt)
        }
        return prior.artifact.permitsRenewal(to: artifact, now: recordedAt)
    }
}

enum SentinelTrialJournal {
    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func location(device: DeviceRecord.ID, identifier: String) throws -> URL {
        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { throw failure() }
        let parent = support.appendingPathComponent("ContinuumNext", isDirectory: true)
            .appendingPathComponent("device-trials", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let key = digest(Data((device.value + "|" + identifier).utf8))
        return parent.appendingPathComponent(key, isDirectory: true)
    }

    static func reserve(_ directory: URL, record: SentinelTrialRecord) throws {
        let bytes = try JSONEncoder().encode(record)
        guard !bytes.isEmpty, bytes.count <= 65_536 else { throw failure() }
        guard mkdir(directory.path, mode_t(0o700)) == 0 else { throw failure() }
        let file = directory.appendingPathComponent("artifact.json")
        try bytes.write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        for url in [file, directory, directory.deletingLastPathComponent()] {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw failure() }
            let result = fsync(fd)
            close(fd)
            guard result == 0 else { throw failure() }
        }
    }

    private static func read(_ directory: URL) throws -> SentinelTrialRecord {
        var dir = stat()
        guard lstat(directory.path, &dir) == 0, dir.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              dir.st_uid == geteuid() else { throw failure() }
        let file = directory.appendingPathComponent("artifact.json")
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw failure() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_size > 0, info.st_size <= 65_536 else { throw failure() }
        let bytes = try handle.read(upToCount: 65_537) ?? Data()
        guard bytes.count == Int(info.st_size), bytes.count <= 65_536,
              let record = try? JSONDecoder().decode(SentinelTrialRecord.self, from: bytes),
              record.recordedAt.timeIntervalSinceReferenceDate.isFinite else { throw failure() }
        return record
    }

    // Walk only the immutable chain of dispatch intents. The next intent is stored
    // under its predecessor. A missing/corrupt child record is unresolved, not retryable.
    static func current(root: URL, evidence: SentinelEvidence) throws -> (URL, SentinelTrialRecord) {
        var cursor = root
        var prior: SentinelTrialRecord?
        for _ in 0..<128 {
            let record = try read(cursor)
            if let prior {
                guard record.follows(prior) else { throw failure() }
            } else if record.baseline != nil || record.updateInputs != nil { throw failure() }
            let next = cursor.appendingPathComponent("renewal", isDirectory: true)
            // If another attempt is recorded, only a matching later launch can settle it.
            var child = stat()
            if lstat(next.path, &child) == 0 {
                guard child.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                      child.st_uid == geteuid() else { throw failure() }
                prior = record
                cursor = next
                continue
            }
            guard errno == ENOENT else { throw failure() }
            guard record.artifact.matches(evidence),
                  record.baseline.map({ evidence.retainsData(from: $0) }) ?? true else { throw failure() }
            return (cursor, record)
        }
        throw failure()
    }

    static func priorRecord(for cursor: URL) throws -> SentinelTrialRecord {
        guard cursor.lastPathComponent == "renewal" else { throw failure() }
        return try read(cursor.deletingLastPathComponent())
    }

    static func failure() -> EngineError {
        EngineError(.renewal, .needsOwner, "The supervised trial journal is missing, unresolved, or could not be reserved. Do not reinstall blindly.")
    }
}

/// Read exactly the fixture's own non-secret evidence file using Apple's paired-device
/// app-data-container tool. Never reads arbitrary app containers or pairing credentials.
enum SentinelEvidenceReader {
    static func read(device: DeviceRecord.ID, identifier: String) throws -> SentinelEvidence {
        guard let id = UUID(uuidString: device.value), identifier.hasPrefix("org.continuum.next.sentinel."),
              identifier.utf8.count <= 155,
              identifier.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 }) else {
            throw SentinelTrialJournal.failure()
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let destination = root.appendingPathComponent("sentinel-evidence.json")
        let result = BoundedProcess(executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
                                    arguments: ["devicectl", "device", "copy", "from", "--device", id.uuidString,
                                                "--domain-type", "appDataContainer", "--domain-identifier", identifier,
                                                "--source", "Documents/sentinel-evidence.json", "--destination", destination.path,
                                                "--timeout", "15"], timeout: 25, limit: 64 << 10).run()
        guard case .exited(let code, _, _, let truncated) = result, code == 0, !truncated else {
            throw EngineError(.renewal, .device, "Open Sentinel on the selected iPhone, then read its evidence again.")
        }
        let handle = try FileHandle(forReadingFrom: destination)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: 16_385) ?? Data()
        guard bytes.count <= 16_384 else { throw SentinelTrialJournal.failure() }
        let evidence = try JSONDecoder().decode(SentinelEvidence.self, from: bytes)
        guard evidence.schema == 1, evidence.identifier == identifier, evidence.opens > 0,
              UUID(uuidString: evidence.token) != nil else { throw SentinelTrialJournal.failure() }
        return evidence
    }
}
#endif
