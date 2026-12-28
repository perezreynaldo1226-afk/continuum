import Foundation
#if canImport(Darwin)
import Darwin
#endif

// What a running copy says about itself.
struct LaunchEvidence {
    let boot: String
    let sequence: Int
    let version: String
    let build: String
    let team: String
    let bundles: [InstalledBundle]
    // The database opened, migrated if needed, and lists the same guest apps.
    let dataReady: Bool
}

struct BackupReceipt: Codable, Equatable {
    let id: UUID
    // Read back and compared after it was written.
    let verified: Bool
}

enum UpdateJournalError: Error, Equatable {
    case busy, unreadable, active, wrongStep, notConfirmed, backupMissing, staleRelease, publisherNotAllowed, noBootSession, portalUnusable
}

// Remembers an update across crashes and restarts. A step that changes
// something outside is written down before it is asked for, and an unclear
// result is settled by looking, never by asking again.
final class UpdateJournal {
    enum Phase: Codable, Equatable {
        case preparing
        case registering(String, askedAt: Date)
        case staged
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

    static let maxBytes = 256 * 1024
    private let folder: URL
    private let lock: Int32
    private var record: Record

    var attempt: Attempt? { record.attempt }
    var accepted: AcceptedRelease? { record.accepted }
    var keys: AcceptedKeys? { record.keys }

    // One owner at a time, on this device, until it is released or ends.
    init(folder: URL) throws {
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
        case .staged: return .install
        case .installing: return .restartAndOpen
        case .needsRecovery: return .recover
        case .updated, .notInstalled: return .none
        }
    }

    // The copy made before an update is kept until the new version has proved itself.
    var mayDeleteBackup: Bool { record.attempt?.phase == .updated }

    func begin(_ plan: UpdatePlan, confirmed: Set<UpdatePlan.Confirmation>, backup: BackupReceipt) throws {
        if let attempt = record.attempt, !attempt.isFinished { throw UpdateJournalError.active }
        guard confirmed == plan.confirmations else { throw UpdateJournalError.notConfirmed }
        try checkPublisher(plan)
        guard backup.verified else { throw UpdateJournalError.backupMissing }
        if let accepted = record.accepted {
            guard plan.release.sequence > accepted.sequence
                    || (plan.release.sequence == accepted.sequence && plan.release.digest == accepted.digest) else { throw UpdateJournalError.staleRelease }
        }
        try save {
            $0.accepted = plan.release
            $0.attempt = Attempt(id: UUID(), plan: plan, backup: backup)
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

    // Also asked right before installing, because a key can be revoked while
    // an update is being prepared.
    private func checkPublisher(_ plan: UpdatePlan) throws {
        guard let keys = record.keys, keys.publishers.contains(plan.release.publisher),
              plan.release.sequence >= keys.releaseFloor else { throw UpdateJournalError.publisherNotAllowed }
    }

    // Nothing outside was changed yet, or only App IDs that stay usable.
    func abandon() throws {
        guard let phase = record.attempt?.phase, phase == .preparing || phase == .staged else { throw UpdateJournalError.wrongStep }
        try save { $0.attempt = nil }
    }

    // `ask` throws when the answer is missing or is an error. Either way the
    // account may have changed, so the next step is to look at it.
    func register(at now: Date, _ ask: (String) throws -> Void) throws {
        guard case .register(let identifier) = next else { throw UpdateJournalError.wrongStep }
        try setPhase(.registering(identifier, askedAt: now))
        try ask(identifier)
    }

    func checkRegistration(_ portal: PortalSnapshot) throws {
        guard let attempt = record.attempt, case .registering(let identifier, let askedAt) = attempt.phase else { throw UpdateJournalError.wrongStep }
        guard portal.isComplete, portal.team == attempt.plan.team, portal.takenAt > askedAt else { throw UpdateJournalError.portalUnusable }
        let exists = portal.contains(identifier)
        try save {
            if exists { $0.attempt?.registered.append(identifier) }
            $0.attempt?.phase = .preparing
        }
    }

    // Signs and uploads into a folder that belongs to this attempt only. The
    // installed app is not touched, so this can fail and be repeated freely.
    func stage(_ work: (UUID) throws -> Void) throws {
        guard next == .stage, let id = record.attempt?.id else { throw UpdateJournalError.wrongStep }
        try work(id)
        try setPhase(.staged)
    }

    // Asked for once per attempt. Whatever the answer, only the next launch
    // can tell what happened.
    func install(boot: String, _ ask: (UUID) throws -> Bool) throws {
        guard next == .install, let id = record.attempt?.id else { throw UpdateJournalError.wrongStep }
        guard !boot.isEmpty else { throw UpdateJournalError.noBootSession }
        if let plan = record.attempt?.plan { try checkPublisher(plan) }
        try save {
            $0.attempt?.installBoot = boot
            $0.attempt?.phase = .installing(boot: boot, answer: nil)
        }
        let answer = try ask(id)
        try setPhase(.installing(boot: boot, answer: answer))
    }

    func resolve(_ evidence: LaunchEvidence) throws {
        guard let attempt = record.attempt, let boot = attempt.installBoot, !attempt.isFinished else { throw UpdateJournalError.wrongStep }
        guard !evidence.boot.isEmpty else { throw UpdateJournalError.noBootSession }
        let plan = attempt.plan
        let isNew = evidence.sequence == plan.release.sequence && evidence.version == plan.version && evidence.build == plan.build
        if isNew {
            let sameIdentity = evidence.team == plan.team
                && evidence.bundles.sorted { $0.role < $1.role } == plan.bundles
            try setPhase(sameIdentity && evidence.dataReady ? .updated : .needsRecovery)
        } else if evidence.sequence == plan.previousSequence {
            // The installer may still be working until the device restarts.
            guard evidence.boot != boot else { return }
            try setPhase(evidence.dataReady ? .notInstalled : .needsRecovery)
        } else {
            try setPhase(.needsRecovery)
        }
    }
}
