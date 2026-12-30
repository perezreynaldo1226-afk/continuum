import CryptoKit
import Foundation

enum HandoffError: Error, Equatable {
    case busy            // Someone holds the lock right now.
    case unreadable      // Missing, damaged, not authentic, or about another installation.
    case stale           // Older than, or other than, what this side saw already.
    case notOwner        // The other side has it, or may have it.
    case notQuiet        // Something that was started is not settled yet.
    case lostRequests    // What came back does not have everything that was handed over.
}

// Who may ask the Apple account or the phone for something: Continuum, or
// Continuum Setup, never both. One small file in Continuum's Documents says so,
// because both can reach it. It is only changed while holding its lock, so
// looking and changing are one step.
//
// The owner is never replaced because time went by, or because it doesn't
// answer. Setup can only take what Continuum put down itself. So an expired copy
// can be repaired if it had put it down before, and not otherwise.
//
// Offline contract. Nothing uses it yet.
final class AccountHandoff {
    enum Side: String, Codable { case app, setup }

    enum State: Codable, Equatable {
        case app                    // Continuum may act.
        case parked                 // Continuum put it down. Either side may take it.
        case setup(UUID)            // This one repair may act, and nobody else.
        case returned               // For Continuum only, which first takes over the record.
    }

    // `record` is the whole account ledger (account.json) as its last owner left
    // it. It moves with the ownership, so there is never anything to merge.
    struct Page: Codable, Equatable {
        var schema = 1
        let installation: String    // The phone and the copy: "UDID/bundle identifier".
        let epoch: UInt64           // One more with every change.
        let state: State
        let record: Data
        var taken: Data? = nil      // The record as Setup got it. All of that has to come back.
    }

    private struct Envelope: Codable {
        let page: Data
        let code: Data
    }

    // What this side saw last, where the other side can't reach it.
    private struct Seen: Codable, Equatable {
        let epoch: UInt64
        let digest: Data
        let state: State
    }

    static let maxBytes = 4 * 1024 * 1024
    private let side: Side
    private let installation: String
    private let key: SymmetricKey
    private let page: URL, lockFile: URL, seen: URL

    // `shared`: the folder both reach. `own`: one that only this side reaches.
    // `key`: from the signing key, which both have anyway.
    init(side: Side, installation: String, signingKey: Data, shared: URL, own: URL) {
        self.side = side
        self.installation = installation
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: .init(data: signingKey), salt: Data(), info: Data("Continuum account handoff 1".utf8), outputByteCount: 32)
        page = shared.appendingPathComponent("handoff.json")
        lockFile = shared.appendingPathComponent("handoff.lock")
        seen = own.appendingPathComponent("handoff-seen.json")
    }

    // MARK: Continuum

    // Everything that Continuum asks for or writes down goes through here: the
    // lock is held until `body` has written it down. A request may leave after
    // that. It is in the record already, so whoever is next leaves it alone.
    // `ledger` is where account.json is.
    func act<T>(ledger: URL, _ body: () throws -> T) throws -> T {
        precondition(side == .app)
        return try locked {
            let now = try currentForApp()
            switch now?.state {
            case .setup: throw HandoffError.notOwner
            case .app: break
            case .returned:
                try takeOver(now!.record, ledger)
                try write(.app, now!.record, after: now)
            case .parked, nil:
                try write(.app, record(ledger), after: now)
            }
            return try body()
        }
    }

    // Continuum has nothing running, and nothing on the phone that is not
    // settled. Called every time it finishes something, so that a copy that
    // expires is parked already. Open App ID requests may stay: they are in the record.
    func park(ledger: URL, isQuiet: Bool) throws {
        precondition(side == .app)
        try locked {
            guard let now = try currentForApp(), now.state == .app else { throw HandoffError.notOwner }
            guard isQuiet else { throw HandoffError.notQuiet }
            try write(.parked, record(ledger), after: now)
        }
    }

    // MARK: Continuum Setup

    // The record to go on with. Again for the same repair after a crash, or if
    // the answer to an earlier try got lost.
    func take(_ repair: UUID) throws -> Data {
        precondition(side == .setup)
        return try locked {
            let now = try current()
            switch now.state {
            case .parked: try write(.setup(repair), now.record, taken: now.record, after: now)
            case .setup(repair): break
            default: throw HandoffError.notOwner
            }
            return now.record
        }
    }

    // Before every request, and after every answer.
    func save(_ record: Data, _ repair: UUID) throws {
        precondition(side == .setup)
        try locked {
            let now = try current()
            guard now.state == .setup(repair) else { throw HandoffError.notOwner }
            try Ledger.check(record, follows: now.taken ?? now.record)
            try write(.setup(repair), record, taken: now.taken ?? now.record, after: now)
        }
    }

    // Afterwards Setup can never act for this repair again.
    func giveBack(_ repair: UUID, isQuiet: Bool) throws {
        precondition(side == .setup)
        try locked {
            let now = try current()
            if now.state == .returned { return }        // The answer got lost.
            guard now.state == .setup(repair) else { throw HandoffError.notOwner }
            guard isQuiet else { throw HandoffError.notQuiet }
            try write(.returned, now.record, after: now)
        }
    }

    // MARK: The file

    private func locked<T>(_ body: () throws -> T) throws -> T {
        let fd = open(lockFile.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HandoffError.unreadable }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw HandoffError.busy }
        return try body()
    }

    private static func isMissing(_ url: URL) -> Bool {
        var info = stat()
        errno = 0
        return lstat(url.path, &info) != 0 && errno == ENOENT
    }

    private func lastSeen() throws -> Seen? {
        if Self.isMissing(seen) { return nil }
        guard let data = try? UpdateFile.read(seen, maxBytes: Self.maxBytes), let last = try? JSONDecoder().decode(Seen.self, from: data) else { throw HandoffError.unreadable }
        return last
    }

    private func current() throws -> Page {
        guard let data = try? UpdateFile.read(page, maxBytes: Self.maxBytes),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              HMAC<SHA256>.isValidAuthenticationCode(envelope.code, authenticating: envelope.page, using: key),
              let now = try? JSONDecoder().decode(Page.self, from: envelope.page), now.schema == 1, now.installation == installation else { throw HandoffError.unreadable }
        let digest = Data(SHA256.hash(data: envelope.page))
        if let last = try lastSeen() {
            guard now.epoch > last.epoch || (now.epoch == last.epoch && digest == last.digest) else { throw HandoffError.stale }
        }
        try remember(Seen(epoch: now.epoch, digest: digest, state: now.state))
        return now
    }

    // nil if there is none, and nobody else can have taken it: Setup only takes
    // what was parked. Someone may have deleted the file in Files.
    private func currentForApp() throws -> Page? {
        do { return try current() } catch HandoffError.unreadable {
            guard let last = try lastSeen() else {
                // A ledger without any handoff yet. A page that can't be read is not that.
                if Self.isMissing(page) { return nil }
                throw HandoffError.unreadable
            }
            guard last.state == .app else { throw HandoffError.unreadable }
            return nil
        }
    }

    private func write(_ state: State, _ record: Data, taken: Data? = nil, after last: Page?) throws {
        let epoch = try max(last?.epoch ?? 0, lastSeen()?.epoch ?? 0) + 1
        do {
            let data = try JSONEncoder().encode(Page(installation: installation, epoch: epoch, state: state, record: record, taken: taken))
            let envelope = Envelope(page: data, code: Data(HMAC<SHA256>.authenticationCode(for: data, using: key)))
            let file = try JSONEncoder().encode(envelope)
            guard file.count <= Self.maxBytes else { throw HandoffError.unreadable }
            try UpdateFile.write(file, to: page)
            try remember(Seen(epoch: epoch, digest: Data(SHA256.hash(data: data)), state: state))
        } catch { throw HandoffError.unreadable }
    }

    private func remember(_ next: Seen) throws {
        guard try lastSeen() != next else { return }
        do { try UpdateFile.write(JSONEncoder().encode(next), to: seen) } catch { throw HandoffError.unreadable }
    }

    // MARK: The ledger's file

    private func record(_ ledger: URL) throws -> Data {
        if Self.isMissing(ledger) { return Ledger.empty }
        guard let data = try? UpdateFile.read(ledger, maxBytes: AccountLedger.maxBytes) else { throw HandoffError.unreadable }
        try Ledger.check(data, follows: data)
        return data
    }

    // Before this side counts as the owner. Doing it twice changes nothing.
    private func takeOver(_ returned: Data, _ ledger: URL) throws {
        try Ledger.check(returned, follows: record(ledger))
        do { try UpdateFile.write(returned, to: ledger) } catch { throw HandoffError.unreadable }
    }

    // As much of account.json as is needed to see that nothing got lost.
    private struct Ledger: Decodable {
        struct Entry: Decodable {
            let team: String, identifier: String
            let state: String?
            func isSame(_ other: Entry) -> Bool { team == other.team && identifier.lowercased() == other.identifier.lowercased() }
        }
        struct Plan: Decodable { let flow: String, attempt: UUID }
        let schema: Int
        let keys: AcceptedKeys?
        let accepted: AcceptedRelease?
        let requests: [Entry], found: [Entry]
        let plans: [Plan]

        static let empty = Data(#"{"schema":1,"requests":[],"found":[],"plans":[]}"#.utf8)

        static func check(_ next: Data, follows last: Data) throws {
            guard let a = try? JSONDecoder().decode(Ledger.self, from: last), let b = try? JSONDecoder().decode(Ledger.self, from: next), a.schema == 1, b.schema == 1 else {
                throw HandoffError.unreadable
            }
            // An open request ends only by being found.
            let kept = a.requests.allSatisfy { r in r.state != "unknown" || b.requests.contains { $0.isSame(r) && $0.state == "unknown" } || b.found.contains { $0.isSame(r) } }
            // The other side's plans are not ours to drop.
            let plans = a.plans.allSatisfy { p in p.flow != "update" || b.plans.contains { $0.flow == p.flow && $0.attempt == p.attempt } }
            guard kept, plans, a.keys == nil || b.keys != nil, a.keys.map({ $0.epoch <= b.keys!.epoch }) ?? true else { throw HandoffError.lostRequests }
            // The newest release may only be forgotten with a newer key list, which has a floor of its own.
            guard let old = a.accepted else { return }
            guard let new = b.accepted else {
                guard let keys = b.keys, !keys.publishers.contains(old.publisher) else { throw HandoffError.lostRequests }
                return
            }
            guard new.sequence > old.sequence || new == old || !(b.keys?.publishers.contains(old.publisher) ?? true) else { throw HandoffError.lostRequests }
        }
    }
}
