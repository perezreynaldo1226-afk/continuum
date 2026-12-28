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
    // Read from its own signature. Needed only after a replacement.
    var certificate: CertificateIdentity? = nil
}

enum UpdateJournalError: Error, Equatable {
    case busy, unreadable, active, wrongStep, notConfirmed, backupMissing, staleRelease, publisherNotAllowed, certificateExpired, noBootSession, portalUnusable, notEnoughAppIDs
    case certificateUnknown
}

// Remembers an update across crashes and restarts. A step that changes
// something outside is written down before it is asked for, and an unclear
// result is settled by looking, never by asking again.
final class UpdateJournal {
    // Thrown when a request certainly never left this device.
    struct NotSent: Error {}

    enum Phase: Codable, Equatable {
        case preparing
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
        // Only when the certificate is replaced. `plan` is part of it then.
        var certificate: CertificatePlan? = nil
        var registered: [String] = []
        // Set when the installer is asked, and kept for the whole attempt.
        var installBoot: String?
        var phase: Phase = .preparing

        var isFinished: Bool { phase == .updated || phase == .notInstalled }
    }

    // A request for an App ID whose result is not known. It belongs to the
    // account, not to one update, so it outlives a cancelled update.
    struct Request: Codable, Equatable {
        enum State: String, Codable { case unknown, notSent }
        let team: String
        let identifier: String
        let askedAt: Date
        var state: State = .unknown
        var checks = 0
        var checkedAt: Date?

        // Looking more often does not help. There is no limit after which a
        // missing App ID counts as never requested.
        var checkAgainAt: Date { checkedAt.map { $0.addingTimeInterval(min(60 * pow(2, Double(checks - 1)), 21_600)) } ?? askedAt }

        fileprivate func isFor(_ identifier: String, _ team: String) -> Bool {
            self.team == team && self.identifier.lowercased() == identifier.lowercased()
        }
    }

    private struct Record: Codable {
        var schema = 1
        var keys: AcceptedKeys?
        var accepted: AcceptedRelease?
        var attempt: Attempt?
        var requests: [Request] = []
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
    // To be shown to the user, also when no update is active.
    var openRequests: [Request] { record.requests.filter { $0.state == .unknown } }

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
        var info = stat()
        errno = 0
        if lstat(url.path, &info) != 0, errno == ENOENT { return Record() }
        guard let data = try? UpdateFile.read(url, maxBytes: maxBytes) else { throw UpdateJournalError.unreadable }
        guard let record = try? JSONDecoder().decode(Record.self, from: data), record.schema == 1 else { throw UpdateJournalError.unreadable }
        return record
    }

    // On disk before it counts. When this fails, the caller must not go on.
    private func save(_ change: (inout Record) -> Void) throws {
        var next = record
        change(&next)
        let data = try JSONEncoder().encode(next)
        guard data.count <= Self.maxBytes else { throw UpdateJournalError.unreadable }
        do { try UpdateFile.write(data, to: folder.appendingPathComponent("update.json")) { record = next } } catch { throw UpdateJournalError.unreadable }
    }

    private func setPhase(_ phase: Phase) throws { try save { $0.attempt?.phase = phase } }

    var next: NextStep {
        guard let attempt = record.attempt else { return .none }
        switch attempt.phase {
        case .preparing:
            guard let identifier = attempt.plan.registrations.first(where: { !attempt.registered.contains($0) }) else { return .stage }
            let isOpen = openRequests.contains { $0.isFor(identifier, attempt.plan.target.team) }
            return isOpen ? .checkRegistration(identifier) : .register(identifier)
        case .staging: return .stage
        case .staged: return .install
        case .installing: return .restartAndOpen
        case .needsRecovery: return .recover
        case .updated, .notInstalled: return .none
        }
    }

    // The copy made before an update is kept until the new version has proved itself.
    var mayDeleteBackup: Bool { record.attempt?.phase == .updated }

    func begin(_ plan: UpdatePlan, release: VerifiedRelease, at now: Date, confirmed: Set<UpdatePlan.Confirmation>, backup: URL) throws {
        if let attempt = record.attempt, !attempt.isFinished { throw UpdateJournalError.active }
        guard confirmed == plan.confirmations else { throw UpdateJournalError.notConfirmed }
        try begin(plan, nil, release: release, at: now, backup: backup)
    }

    // Replaces the certificate. One at a time with updates, with the same steps
    // and the same rules, but it needs to know more before each of them.
    func begin(_ plan: CertificatePlan, release: VerifiedRelease, at now: Date, confirmed: Set<CertificatePlan.Confirmation>, backup: URL) throws {
        if let attempt = record.attempt, !attempt.isFinished { throw UpdateJournalError.active }
        guard confirmed == plan.confirmations else { throw UpdateJournalError.notConfirmed }
        try begin(plan.update, plan, release: release, at: now, backup: backup)
    }

    private func begin(_ plan: UpdatePlan, _ certificate: CertificatePlan?, release: VerifiedRelease, at now: Date, backup: URL) throws {
        guard plan.release == release.accepted else { throw UpdateJournalError.staleRelease }
        try checkPermission(plan, release.file, at: now)
        if let accepted = record.accepted {
            guard plan.release.sequence > accepted.sequence
                    || (plan.release.sequence == accepted.sequence && plan.release.digest == accepted.digest) else { throw UpdateJournalError.staleRelease }
        }
        // Reads the whole backup, and only takes one of the copy being updated.
        guard let receipt = try? UpdateBackup.verify(backup).receipt, receipt.owner == plan.previous else { throw UpdateJournalError.backupMissing }
        try save {
            $0.accepted = plan.release
            $0.attempt = Attempt(id: UUID(), plan: plan, release: release.file, backup: receipt, certificate: certificate)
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

    private func checkCertificate(_ evidence: CertificateEvidence?, at now: Date, isSigned: Bool) throws {
        guard let plan = record.attempt?.certificate else {
            // An ordinary update is not the way to change it.
            guard evidence == nil else { throw UpdateJournalError.wrongStep }
            return
        }
        guard let evidence else { throw UpdateJournalError.certificateUnknown }
        try plan.check(evidence, at: now, isSigned: isSigned)
    }

    // Nothing outside was changed yet, or only App IDs that stay usable. An
    // open request is kept, so that a later update cannot send it again.
    func abandon() throws {
        switch record.attempt?.phase {
        case .preparing, .staging, .staged: try save { $0.attempt = nil }
        default: throw UpdateJournalError.wrongStep
        }
    }

    // `ask` throws when the answer is missing or is an error. Either way the
    // account may have changed, so the next step is to look at it. Only
    // `NotSent` means that nothing can still arrive. Takes a new look at the
    // account first, because it may have changed since the plan was made.
    func register(at now: Date, _ portal: PortalSnapshot, _ ask: (String) throws -> Void) throws {
        guard case .register(let identifier) = next, let attempt = record.attempt else { throw UpdateJournalError.wrongStep }
        try checkPermission(at: now)
        let team = attempt.plan.target.team
        guard portal.isCurrent(team, at: now), record.requests.allSatisfy({ !$0.isFor(identifier, team) || portal.takenAt > $0.askedAt }) else { throw UpdateJournalError.portalUnusable }
        if portal.contains(identifier) {
            return try save { Self.settle(identifier, team, &$0) }
        }
        // Another open request may still take a place.
        let wanted = attempt.plan.registrations.filter { !attempt.registered.contains($0) } + openRequests.filter { $0.team == team }.map(\.identifier)
        guard let remaining = portal.remaining, Set(wanted.filter { !portal.contains($0) }.map { $0.lowercased() }).count <= remaining else {
            throw UpdateJournalError.notEnoughAppIDs
        }
        try save {
            $0.requests.removeAll { $0.isFor(identifier, team) }
            $0.requests.append(Request(team: team, identifier: identifier, askedAt: now))
        }
        do { try ask(identifier) } catch let error as NotSent {
            try save { record in
                for index in record.requests.indices where record.requests[index].isFor(identifier, team) { record.requests[index].state = .notSent }
            }
            throw error
        }
    }

    // Looks for every open request of this team, with or without an update.
    // Finding the App ID settles the request. Not finding it proves nothing: the
    // request may still arrive, so it stays open and is not sent again.
    // Only a list read just now counts, and only if it is newer than the last
    // look: an App ID that existed once may have expired since.
    // Returns what was found.
    func checkRegistrations(_ portal: PortalSnapshot, at now: Date) throws -> [String] {
        let open = openRequests.filter { $0.team == portal.team && portal.takenAt > ($0.checkedAt ?? $0.askedAt) }
        guard !openRequests.isEmpty else { throw UpdateJournalError.wrongStep }
        guard portal.isCurrent(portal.team, at: now), !open.isEmpty else { throw UpdateJournalError.portalUnusable }
        let found = open.map(\.identifier).filter(portal.contains)
        try save { record in
            for identifier in found { Self.settle(identifier, portal.team, &record) }
            for index in record.requests.indices where open.contains(record.requests[index]) {
                record.requests[index].checks += 1
                record.requests[index].checkedAt = portal.takenAt
            }
        }
        return found
    }

    private static func settle(_ identifier: String, _ team: String, _ record: inout Record) {
        record.requests.removeAll { $0.isFor(identifier, team) }
        guard let plan = record.attempt?.plan, plan.target.team == team,
              let planned = plan.registrations.first(where: { $0.lowercased() == identifier.lowercased() }) else { return }
        record.attempt?.registered.append(planned)
    }

    // Signs and uploads into a folder with this name only. The installed app is
    // not touched, so this can fail and be repeated at once, under a new name.
    func stage(at now: Date, certificate evidence: CertificateEvidence? = nil, _ work: (UUID) throws -> Void) throws {
        guard next == .stage else { throw UpdateJournalError.wrongStep }
        try checkPermission(at: now)
        try checkCertificate(evidence, at: now, isSigned: false)
        let upload = UUID()
        try setPhase(.staging(upload))
        try work(upload)
        try setPhase(.staged(upload))
    }

    // Asked for once per attempt. Whatever the answer, only the next launch
    // can tell what happened. `ask` gets the name of the finished upload.
    // The backup is read again, because this is the last moment it can be replaced.
    func install(boot: String, at now: Date, backup: URL, certificate evidence: CertificateEvidence? = nil, _ ask: (UUID) throws -> Bool) throws {
        guard case .staged(let upload) = record.attempt?.phase else { throw UpdateJournalError.wrongStep }
        guard !boot.isEmpty else { throw UpdateJournalError.noBootSession }
        try checkPermission(at: now)
        try checkCertificate(evidence, at: now, isSigned: true)
        guard try UpdateBackup.verify(backup).receipt == record.attempt?.backup else { throw UpdateJournalError.backupMissing }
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
        var isTarget = evidence.identity == plan.target, isPrevious = evidence.identity == plan.previous
        if let certificate = attempt.certificate {
            // The identity can be the same before and after.
            guard let found = evidence.certificate, found.isComplete else { throw UpdateJournalError.certificateUnknown }
            isTarget = isTarget && found == certificate.new
            isPrevious = isPrevious && found == certificate.old.identity
        }
        if isTarget {
            try setPhase(evidence.dataReady ? .updated : .needsRecovery)
        } else if isPrevious {
            // The installer may still be working until the device restarts.
            guard evidence.boot != boot else { return }
            try setPhase(evidence.dataReady ? .notInstalled : .needsRecovery)
        } else {
            // Neither copy exactly, so it proves nothing about either.
            try setPhase(.needsRecovery)
        }
    }
}
