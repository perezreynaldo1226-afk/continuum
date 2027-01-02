import ContinuumCore
import CryptoKit
import Darwin
import Foundation

struct LocalFixtureIntent: Codable, Equatable, Sendable {
    let schema: Int
    let plan: UUID
    let device: DeviceRecord.ID
    let identifier: String
    let fingerprint: PackageDigest
    let executableSHA256: String
    let profileSHA256: String
    let before: LocalFixtureEvidence
    let recordedAt: Date

    init(plan: UUID, device: DeviceRecord.ID, identifier: String, fingerprint: PackageDigest,
         executableSHA256: String, profileSHA256: String, before: LocalFixtureEvidence, recordedAt: Date) {
        self.schema = 1
        self.plan = plan
        self.device = device
        self.identifier = identifier
        self.fingerprint = fingerprint
        self.executableSHA256 = executableSHA256
        self.profileSHA256 = profileSHA256
        self.before = before
        self.recordedAt = recordedAt
    }
}

/// A deliberately one-shot self-update trial. The durable reservation is never
/// deleted or automatically retried, including if the process dies mid-install.
/// This follows the existing Mac SentinelTrialJournal reservation pattern.
struct LocalFixtureInstallJournal: Sendable {
    let parent: URL

    private func location(device: DeviceRecord.ID, identifier: String) throws -> URL {
        guard parent.isFileURL, !device.value.isEmpty, device.value.utf8.count <= 256,
              identifier.hasPrefix("org.continuum.next.sentinel."), identifier.utf8.count <= 155,
              identifier.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 })
        else { throw failure() }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(parent.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw failure() }
        let name = SHA256.hash(data: Data((device.value + "|" + identifier).utf8))
            .map { String(format: "%02x", $0) }.joined()
        return parent.appendingPathComponent(name, isDirectory: true)
    }

    func requireUnused(device: DeviceRecord.ID, identifier: String) throws {
        let directory = try location(device: device, identifier: identifier)
        var info = stat()
        guard lstat(directory.path, &info) != 0, errno == ENOENT else { throw failure() }
    }

    func reserve(_ intent: LocalFixtureIntent) throws {
        let directory = try location(device: intent.device, identifier: intent.identifier)
        guard mkdir(directory.path, mode_t(0o700)) == 0 else { throw failure() }
        let file = directory.appendingPathComponent("intent.json")
        let data = try JSONEncoder().encode(intent)
        guard data.count <= 65_536 else { throw failure() }
        try data.write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        for url in [file, directory, parent] {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw failure() }
            let result = fsync(fd)
            close(fd)
            guard result == 0 else { throw failure() }
        }
    }

    func read(device: DeviceRecord.ID, identifier: String) throws -> LocalFixtureIntent {
        let directory = try location(device: device, identifier: identifier)
        var dir = stat()
        guard lstat(directory.path, &dir) == 0, dir.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw failure() }
        let file = directory.appendingPathComponent("intent.json")
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_nlink == 1, info.st_size > 0, info.st_size <= 65_536 else { throw failure() }
        let bytes = try handle.read(upToCount: 65_537) ?? Data()
        guard bytes.count == Int(info.st_size), bytes.count <= 65_536,
              let intent = try? JSONDecoder().decode(LocalFixtureIntent.self, from: bytes),
              intent.schema == 1, intent.device == device, intent.identifier == identifier,
              intent.before.valid, intent.before.identifier == identifier,
              intent.before.version == LocalFixtureTrial.bootstrapVersion, intent.before.build == LocalFixtureTrial.bootstrapBuild,
              intent.before.profileSHA256 == intent.profileSHA256,
              intent.recordedAt.timeIntervalSinceReferenceDate.isFinite,
              intent.fingerprint.size > 0, LocalFixtureInstall.isHash(intent.fingerprint.sha256),
              LocalFixtureInstall.isHash(intent.executableSHA256), LocalFixtureInstall.isHash(intent.profileSHA256)
        else { throw failure() }
        return intent
    }

    private func failure() -> EngineError {
        EngineError(.connect, .needsOwner, "A local fixture intent is missing, unresolved or already reserved. Do not retry.")
    }
}
