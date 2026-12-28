import Foundation
#if canImport(Darwin)
import Darwin
#endif

// What a running copy says about itself.
struct LaunchEvidence {
    let boot: String
    let identity: CopyIdentity
    // The database opened, migrated if needed, and lists the same guest apps.
    let dataReady: Bool
}

struct BackupReceipt: Codable, Equatable {
    let id: UUID
    // Read back and compared after it was written.
    let verified: Bool
}

enum UpdateJournalError: Error, Equatable {
    case busy, unreadable, active, wrongStep, notConfirmed, backupMissing, staleRelease, publisherNotAllowed, certificateExpired, noBootSession, portalUnusable
}

// Remembers an update across crashes and restarts. A step that changes
// something outside is written down before it is asked for, and an unclear
// result is settled by looking, never by asking again.
final class UpdateJournal {
    // Thrown when a request certainly never left this device.
    struct NotSent: Error {}

    enum Phase: Codable, Equatable {
        case preparing
        case registering(String, askedAt: Date)
        // Every upload gets a name of its own, so one that failed or arrives
        // late can never become part of the next.
        case staging(UUID)
        case staged(UUID)
        // The answer is kept for the log. It proves nothing either way.
        case installing(boot: String, answer: Bool?)
        case updated
        case notInstalled
        case needsRecovery
    }

    enum NextStep: Equatable { case none, register(String), checkRegistration(String), stage, install, restartAndOpen, recover }

    struct Attempt: Codable, Equatable {
        let id: UUID
        let plan: UpdatePlan
        // The signed release, checked again before every outside step.
        let release: Data
        let backup: BackupReceipt
        var registered: [String] = []
        // Set when the installer is asked, and kept for the whole attempt.
        var installBoot: String?
        var phase: Phase = .preparing

        var isFinished: Bool { phase == .updated || phase == .notInstalled }
    }

    private struct Record: Codable {
        var schema = 1
        var keys: AcceptedKeys?
        var accepted: AcceptedRelease?
        var attempt: Attempt?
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
    var keys: AcceptedKeys? { record.keys }

    // One owner at a time, on this device, until it is released or ends.
    init(folder: URL, root: UpdateRoot, channel: String, os: OperatingSystemVersion) throws {
        let fd = open(folder.appendingPathComponent("update.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw UpdateJournalError.unreadable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw UpdateJournalError.busy
        }
        do { record = try Self.load(folder.appendingPathComponent("update.json")) } catch {
            close(fd)
            throw error
        }
        lock = fd
        self.folder = folder
        self.root = root
        self.channel = channel
        self.os = os
    }

    deinit { close(lock) }

    // Only a missing file means that no update was started.
    private static func load(_ url: URL) throws -> Record {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return Record() }
        guard fd >= 0 else { throw UpdateJournalError.unreadable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxBytes else { throw UpdateJournalError.unreadable }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = pread(fd, &buffer, buffer.count, off_t(data.count))
            if count < 0, errno == EINTR { continue }
            guard count >= 0, data.count + count <= maxBytes else { throw UpdateJournalError.unreadable }
            if count == 0 { break }
            data.append(contentsOf: buffer[..<count])
        }
        guard let record = try? JSONDecoder().decode(Record.self, from: data), record.schema == 1 else { throw UpdateJournalError.unreadable }
        return record
    }

    // On disk before it counts. When this fails, the caller must not go on.
    private func save(_ change: (inout Record) -> Void) throws {
        var next = record
        change(&next)
        let data = try JSONEncoder().encode(next)
        guard data.count <= Self.maxBytes else { throw UpdateJournalError.unreadable }
        let temporary = folder.appendingPathComponent("update.\(UUID().uuidString).tmp").path
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw UpdateJournalError.unreadable }
        defer { close(fd) }
        var done = 0
        let written = data.withUnsafeBytes { bytes -> Bool in
            while done < bytes.count {
                let count = write(fd, bytes.baseAddress! + done, bytes.count - done)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                done += count
            }
            return true
        }
        guard written, Self.flush(fd), rename(temporary, folder.appendingPathComponent("update.json").path) == 0 else {
            unlink(temporary)
            throw UpdateJournalError.unreadable
        }
        // The new file is in place. Follow it even if the folder cannot be flushed.
        record = next
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw UpdateJournalError.unreadable }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw UpdateJournalError.unreadable }
    }

    private static func flush(_ fd: Int32) -> Bool {
        #if os(Linux)
        return fsync(fd) == 0
        #else
        return fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0
        #endif
    }

    private func setPhase(_ phase: Phase) throws { try save { $0.attempt?.phase = phase } }

    var next: NextStep {
        guard let attempt = record.attempt else { return .none }
        switch attempt.phase {
        case .preparing:
            return attempt.plan.registrations.first { !attempt.registered.contains($0) }.map { .register($0) } ?? .stage
        case .registering(let identifier, _): return .checkRegistration(identifier)
        case .staging: return .stage
        case .staged: return .install
        case .installing: return .restartAndOpen
        case .needsRecovery: return .recover
        case .updated, .notInstalled: return .none
        }
    }

    // The copy made before an update is kept until the new version has proved itself.
    var mayDeleteBackup: Bool { record.attempt?.phase == .updated }

    func begin(_ plan: UpdatePlan, release: VerifiedRelease, at now: Date, confirmed: Set<UpdatePlan.Confirmation>, backup: BackupReceipt) throws {
        if let attempt = record.attempt, !attempt.isFinished { throw UpdateJournalError.active }
        guard confirmed == plan.confirmations else { throw UpdateJournalError.notConfirmed }
        guard plan.release == release.accepted else { throw UpdateJournalError.staleRelease }
        try checkPermission(plan, release.file, at: now)
        guard backup.verified else { throw UpdateJournalError.backupMissing }
        if let accepted = record.accepted {
            guard plan.release.sequence > accepted.sequence
                    || (plan.release.sequence == accepted.sequence && plan.release.digest == accepted.digest) else { throw UpdateJournalError.staleRelease }
        }
        try save {
            $0.accepted = plan.release
            $0.attempt = Attempt(id: UUID(), plan: plan, release: release.file, backup: backup)
        }
    }

    // Remembers a verified key list. An older one is refused from then on.
    func adopt(_ keys: PublisherKeys) throws {
        try keys.accepted.follow(record.keys)
        try save {
            $0.keys = keys.accepted
            // A stolen key could have used up the release numbers. Once that
            // key is revoked, the floor set by the root counts instead.
            if let release = $0.accepted, !keys.accepted.publishers.contains(release.publisher) { $0.accepted = nil }
        }
    }

    // Asked before every outside step. A key can be revoked or limited, and a
    // key, list, release or certificate can expire, while an update waits. The
    // signed files are checked again from the root, not remembered as valid.
    private func checkPermission(_ plan: UpdatePlan, _ release: Data, at now: Date) throws {
        guard let list = record.keys?.file else { throw UpdateJournalError.publisherNotAllowed }
        let keys = try root.verify(list, accepted: record.keys, now: now)
        let current = try UpdateTrust(publishers: keys, channel: channel).verify(release, accepted: nil, os: os, now: now)
        guard current.accepted == plan.release else { throw UpdateJournalError.publisherNotAllowed }
        guard plan.certificateExpiresAt > now else { throw UpdateJournalError.certificateExpired }
    }

    private func checkPermission(at now: Date) throws {
        guard let attempt = record.attempt else { throw UpdateJournalError.wrongStep }
        try checkPermission(attempt.plan, attempt.release, at: now)
    }

    // Nothing outside was changed yet, or only App IDs that stay usable.
    func abandon() throws {
        switch record.attempt?.phase {
        case .preparing, .staging, .staged: try save { $0.attempt = nil }
        default: throw UpdateJournalError.wrongStep
        }
    }

    // `ask` throws when the answer is missing or is an error. Either way the
    // account may have changed, so the next step is to look at it. Only
    // `NotSent` means that nothing can still arrive.
    func register(at now: Date, _ ask: (String) throws -> Void) throws {
        guard case .register(let identifier) = next else { throw UpdateJournalError.wrongStep }
        try checkPermission(at: now)
        try setPhase(.registering(identifier, askedAt: now))
        do { try ask(identifier) } catch let error as NotSent {
            try setPhase(.preparing)
            throw error
        }
    }

    // Finding the App ID settles the request. Not finding it proves nothing: the
    // request may still arrive, so it stays open and is not sent again.
    // Returns whether it was found.
    func checkRegistration(_ portal: PortalSnapshot) throws -> Bool {
        guard let attempt = record.attempt, case .registering(let identifier, let askedAt) = attempt.phase else { throw UpdateJournalError.wrongStep }
        guard portal.isComplete, portal.team == attempt.plan.target.team, portal.takenAt > askedAt else { throw UpdateJournalError.portalUnusable }
        guard portal.contains(identifier) else { return false }
        try save {
            $0.attempt?.registered.append(identifier)
            $0.attempt?.phase = .preparing
        }
        return true
    }

    // Signs and uploads into a folder with this name only. The installed app is
    // not touched, so this can fail and be repeated at once, under a new name.
    func stage(at now: Date, _ work: (UUID) throws -> Void) throws {
        guard next == .stage else { throw UpdateJournalError.wrongStep }
        try checkPermission(at: now)
        let upload = UUID()
        try setPhase(.staging(upload))
        try work(upload)
        try setPhase(.staged(upload))
    }

    // Asked for once per attempt. Whatever the answer, only the next launch
    // can tell what happened. `ask` gets the name of the finished upload.
    func install(boot: String, at now: Date, _ ask: (UUID) throws -> Bool) throws {
        guard case .staged(let upload) = record.attempt?.phase else { throw UpdateJournalError.wrongStep }
        guard !boot.isEmpty else { throw UpdateJournalError.noBootSession }
        try checkPermission(at: now)
        try save {
            $0.attempt?.installBoot = boot
            $0.attempt?.phase = .installing(boot: boot, answer: nil)
        }
        let answer = try ask(upload)
        try setPhase(.installing(boot: boot, answer: answer))
    }

    func resolve(_ evidence: LaunchEvidence) throws {
        guard let attempt = record.attempt, let boot = attempt.installBoot, !attempt.isFinished else { throw UpdateJournalError.wrongStep }
        guard !evidence.boot.isEmpty else { throw UpdateJournalError.noBootSession }
        let plan = attempt.plan
        if evidence.identity == plan.target {
            try setPhase(evidence.dataReady ? .updated : .needsRecovery)
        } else if evidence.identity == plan.previous {
            // The installer may still be working until the device restarts.
            guard evidence.boot != boot else { return }
            try setPhase(evidence.dataReady ? .notInstalled : .needsRecovery)
        } else {
            // Neither copy exactly, so it proves nothing about either.
            try setPhase(.needsRecovery)
        }
    }
}
