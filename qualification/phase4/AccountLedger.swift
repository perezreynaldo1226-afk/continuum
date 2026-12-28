import Foundation
#if canImport(Darwin)
import Darwin
#endif

enum UpdateJournalError: Error, Equatable {
    case busy, unreadable, active, wrongStep, notConfirmed, backupMissing, staleRelease, publisherNotAllowed, certificateExpired, noBootSession, portalUnusable, notEnoughAppIDs
    case certificateUnknown
}

// What belongs to the Apple account and the publisher, not to one update or one
// installation: open App ID requests, the accepted key list and the newest
// accepted release. There is one for this device, and every flow that asks the
// account for something goes through it. Otherwise two of them could ask for
// the same App ID, or for the same last free place.
final class AccountLedger {
    enum Flow: String, Codable { case update, bootstrap }

    // Thrown when a request certainly never left this device.
    struct NotSent: Error {}

    // A request for an App ID whose result is not known. It outlives the flow
    // that sent it.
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

        func isFor(_ identifier: String, _ team: String) -> Bool { self.team == team && self.identifier.lowercased() == identifier.lowercased() }
    }

    // Seen in the account. An older list cannot show that it is missing.
    private struct Found: Codable {
        let team: String
        let identifier: String
        let seenAt: Date
        func isFor(_ identifier: String, _ team: String) -> Bool { self.team == team && self.identifier.lowercased() == identifier.lowercased() }
    }

    // App IDs a flow still needs. Whoever planned first gets the free places.
    private struct Plan: Codable, Equatable {
        let flow: Flow
        let attempt: UUID
        let release: AcceptedRelease
        let team: String
        let identifiers: [String]
    }

    private struct Record: Codable {
        var schema = 1
        var keys: AcceptedKeys?
        var accepted: AcceptedRelease?
        var requests: [Request] = []
        var found: [Found] = []
        var plans: [Plan] = []
    }

    static let maxBytes = 1024 * 1024
    private let folder: URL
    private let lock: Int32
    private var record: Record

    var keys: AcceptedKeys? { record.keys }
    var accepted: AcceptedRelease? { record.accepted }
    // To be shown to the user, also when nothing is active.
    var openRequests: [Request] { record.requests.filter { $0.state == .unknown } }
    func isOpen(_ identifier: String, _ team: String) -> Bool { openRequests.contains { $0.isFor(identifier, team) } }

    // One owner at a time, until it is released or ends. Flows in the same
    // process share the object and use it from one thread. A flow opens this
    // first and its own record second, so two processes cannot wait for each other.
    init(folder: URL) throws {
        let fd = open(folder.appendingPathComponent("account.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw UpdateJournalError.unreadable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw UpdateJournalError.busy
        }
        do { record = try Self.load(folder.appendingPathComponent("account.json")) } catch {
            close(fd)
            throw error
        }
        lock = fd
        self.folder = folder
    }

    deinit { close(lock) }

    // Only a missing file means that nothing was ever asked.
    private static func load(_ url: URL) throws -> Record {
        var info = stat()
        errno = 0
        if lstat(url.path, &info) != 0, errno == ENOENT { return Record() }
        guard let data = try? UpdateFile.read(url, maxBytes: maxBytes), let record = try? JSONDecoder().decode(Record.self, from: data), record.schema == 1 else {
            throw UpdateJournalError.unreadable
        }
        return record
    }

    // On disk before it counts. When this fails, the caller must not go on.
    private func save(_ change: (inout Record) -> Void) throws {
        var next = record
        change(&next)
        let data = try JSONEncoder().encode(next)
        guard data.count <= Self.maxBytes else { throw UpdateJournalError.unreadable }
        do { try UpdateFile.write(data, to: folder.appendingPathComponent("account.json")) { record = next } } catch { throw UpdateJournalError.unreadable }
    }

    // MARK: Publisher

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

    // Asked before every outside step as well: another flow may have accepted a
    // newer release since this one was planned.
    func checkIsNotOlder(_ release: AcceptedRelease) throws {
        guard let accepted = record.accepted else { return }
        guard release.sequence > accepted.sequence || (release.sequence == accepted.sequence && release.digest == accepted.digest) else { throw UpdateJournalError.staleRelease }
    }

    // MARK: Plans

    // Accepts the release, and keeps places for its App IDs.
    func begin(_ flow: Flow, _ attempt: UUID, _ release: AcceptedRelease, team: String, identifiers: [String]) throws {
        try checkIsNotOlder(release)
        try save {
            $0.accepted = release
            $0.plans.removeAll { $0.flow == flow }
            $0.plans.append(Plan(flow: flow, attempt: attempt, release: release, team: team, identifiers: identifiers))
        }
    }

    // Called when a flow ends, and whenever its own record is opened, because a
    // crash can come between the two files. Open requests stay.
    func keepPlan(of flow: Flow, only attempt: UUID?) throws {
        guard record.plans.contains(where: { $0.flow == flow && $0.attempt != attempt }) else { return }
        try save { $0.plans.removeAll { $0.flow == flow && $0.attempt != attempt } }
    }

    // What a new plan of this flow has to leave room for: every open request,
    // and what the other flows still plan to ask for. Only to show it to the
    // user before anything begins. `register` decides for itself.
    func reservations(besides flow: Flow) -> [Request] {
        openRequests + record.plans.filter { $0.flow != flow }.flatMap { plan in
            plan.identifiers.filter { name in !isOpen(name, plan.team) && !record.found.contains { $0.isFor(name, plan.team) } }
                .map { Request(team: plan.team, identifier: $0, askedAt: .distantPast, state: .notSent) }
        }
    }

    // MARK: Requests

    // A list from before a request, or from the last look at it, says nothing
    // about what came of it. It counts for every request of the team, because
    // each of them changes how many places are left. That a request was never
    // sent has to show in a new list as well.
    private func isNewer(_ portal: PortalSnapshot) -> Bool {
        record.requests.allSatisfy { $0.team != portal.team || portal.takenAt > max($0.askedAt, $0.checkedAt ?? $0.askedAt) }
    }

    // Returns true if the App ID is there already, and false once it was asked
    // for. `ask` throws when the answer is missing or is an error. Either way
    // the account may have changed, so the next step is to look at it. Only
    // `NotSent` means that nothing can still arrive. `wanted` is everything the
    // attempt still needs. Takes a new look at the account first.
    func register(_ identifier: String, for flow: Flow, _ attempt: UUID, team: String, wanted: [String], at now: Date, _ portal: PortalSnapshot,
                  _ ask: (String) throws -> Void) throws -> Bool {
        guard let place = record.plans.firstIndex(where: { $0.flow == flow && $0.attempt == attempt && $0.team == team }),
              record.plans[place].identifiers.contains(identifier), !isOpen(identifier, team) else { throw UpdateJournalError.wrongStep }
        try checkIsNotOlder(record.plans[place].release)
        // A flow that planned earlier may still take a place.
        guard try !request(identifier, team, needs: wanted + record.plans[..<place].filter { $0.team == team }.flatMap(\.identifiers), at: now, portal) else { return true }
        do { try ask(identifier) } catch let error as NotSent {
            try notSent(identifier, team: team)
            throw error
        }
        return false
    }

    // The same for an app that no flow planned, such as one the user installs.
    // Every plan comes first. The caller asks right after this returned false,
    // and calls `notSent` only when nothing can still arrive.
    func request(_ identifier: String, team: String, at now: Date, _ portal: PortalSnapshot) throws -> Bool {
        guard !isOpen(identifier, team) else { throw UpdateJournalError.wrongStep }
        return try request(identifier, team, needs: record.plans.filter { $0.team == team }.flatMap(\.identifiers), at: now, portal)
    }

    func notSent(_ identifier: String, team: String) throws {
        try save { record in
            for index in record.requests.indices where record.requests[index].isFor(identifier, team) { record.requests[index].state = .notSent }
        }
    }

    // The account itself answered that it made this App ID. An error, or an
    // answer without the App ID, is not enough. See `checkRequests` for those.
    func answered(_ identifier: String, team: String, at now: Date) throws {
        guard isOpen(identifier, team) else { throw UpdateJournalError.wrongStep }
        try save { Self.settle([identifier], .init(team: team, takenAt: now, isComplete: false, identifiers: [identifier], remaining: nil), &$0) }
    }

    private func request(_ identifier: String, _ team: String, needs: [String], at now: Date, _ portal: PortalSnapshot) throws -> Bool {
        guard portal.isCurrent(team, at: now), isNewer(portal) else { throw UpdateJournalError.portalUnusable }
        if portal.contains(identifier) {
            try save { Self.settle([identifier], portal, &$0) }
            return true
        }
        // Another App ID that was seen and is not in this list has expired only
        // if the list is newer. Otherwise the number of places is not true either.
        guard record.found.allSatisfy({ $0.team != team || portal.contains($0.identifier) || portal.takenAt > $0.seenAt }) else { throw UpdateJournalError.portalUnusable }
        // Another open request may still take a place as well.
        let all = [identifier] + needs + openRequests.filter { $0.team == team }.map(\.identifier)
        guard let remaining = portal.remaining, Set(all.filter { !portal.contains($0) }.map { $0.lowercased() }).count <= remaining else {
            throw UpdateJournalError.notEnoughAppIDs
        }
        try save {
            $0.requests.removeAll { $0.isFor(identifier, team) }
            $0.found.removeAll { $0.isFor(identifier, team) }
            $0.requests.append(Request(team: team, identifier: identifier, askedAt: now))
        }
        return false
    }

    // Looks for every open request of this team, whichever flow sent it.
    // Finding the App ID settles the request. Not finding it proves nothing: the
    // request may still arrive, so it stays open and is not sent again.
    // Only a list read just now counts, and only if it is newer than the last
    // look: an App ID that existed once may have expired since.
    // Returns what was found.
    func checkRequests(_ portal: PortalSnapshot, at now: Date) throws -> [String] {
        let open = openRequests.filter { $0.team == portal.team && portal.takenAt > ($0.checkedAt ?? $0.askedAt) }
        guard !openRequests.isEmpty else { throw UpdateJournalError.wrongStep }
        guard portal.isCurrent(portal.team, at: now), !open.isEmpty else { throw UpdateJournalError.portalUnusable }
        let found = open.map(\.identifier).filter(portal.contains)
        try save { record in
            Self.settle(found, portal, &record)
            for index in record.requests.indices where open.contains(record.requests[index]) {
                record.requests[index].checks += 1
                record.requests[index].checkedAt = portal.takenAt
            }
        }
        return found
    }

    private static func settle(_ identifiers: [String], _ portal: PortalSnapshot, _ record: inout Record) {
        for identifier in identifiers {
            let seenAt = record.found.filter { $0.isFor(identifier, portal.team) }.map(\.seenAt).max() ?? portal.takenAt
            record.requests.removeAll { $0.isFor(identifier, portal.team) }
            record.found.removeAll { $0.isFor(identifier, portal.team) }
            record.found.append(Found(team: portal.team, identifier: identifier, seenAt: max(seenAt, portal.takenAt)))
        }
    }
}
