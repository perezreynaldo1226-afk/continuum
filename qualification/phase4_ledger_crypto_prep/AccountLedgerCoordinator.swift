import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Offline reference implementation of the single unified account ledger contract
// shared across updates, certificate replacement, and initial installation.
//
// Enforces:
//   - Single durable file & exclusive flock (`account-ledger.lock` / `account-ledger.json`).
//   - At most ONE active mutating flow owner per account at a time.
//   - Account-scoped pending App ID requests preserved across abandonment and flow changes.
//   - Conservative reserve-all portal checks and strictly-newer snapshot requirements.
//   - Monotonic publisher key epoch and release rollback floor across all flows.
//   - Fail-closed migration from legacy separate update/bootstrap ledger files.

enum ActiveFlowKind: String, Codable, Equatable {
    case update
    case certificateReplacement
    case bootstrap
}

struct ActiveFlowOwner: Codable, Equatable {
    let kind: ActiveFlowKind
    let attemptID: UUID
    let team: String
    let acquiredAt: Date
}

struct UnifiedAccountState: Codable, Equatable {
    var schema = 1
    var keys: AcceptedKeys?
    var acceptedRelease: AcceptedRelease?
    var activeOwner: ActiveFlowOwner?
    var requests: [UpdateJournal.Request] = []
}

enum AccountLedgerError: Error, Equatable {
    case busy
    case unreadable
    case ownerConflict(existing: ActiveFlowOwner)
    case notOwner
    case portalUnusable
    case notEnoughAppIDs(needed: Int, remaining: Int)
    case requestAlreadyOpen(identifier: String)
    case staleRelease
    case conflictingRelease
    case rollbackKeys
    case migrationConflict(String)
}

final class AccountLedgerCoordinator {
    static let maxBytes = 1024 * 1024
    static let lockFileName = "account-ledger.lock"
    static let stateFileName = "account-ledger.json"

    private let folder: URL
    private let lockFD: Int32
    private(set) var state: UnifiedAccountState

    var openRequests: [UpdateJournal.Request] {
        state.requests.filter { $0.state == .unknown }
    }

    init(folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lockPath = folder.appendingPathComponent(Self.lockFileName).path
        let fd = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AccountLedgerError.unreadable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw AccountLedgerError.busy
        }
        do {
            state = try Self.load(folder.appendingPathComponent(Self.stateFileName))
        } catch {
            close(fd)
            throw error
        }
        self.folder = folder
        self.lockFD = fd
    }

    deinit { close(lockFD) }

    private static func load(_ url: URL) throws -> UnifiedAccountState {
        var info = stat()
        errno = 0
        if lstat(url.path, &info) != 0, errno == ENOENT { return UnifiedAccountState() }
        guard let data = try? UpdateFile.read(url, maxBytes: maxBytes),
              let decoded = try? JSONDecoder().decode(UnifiedAccountState.self, from: data),
              decoded.schema == 1 else {
            throw AccountLedgerError.unreadable
        }
        return decoded
    }

    private func save(_ mutate: (inout UnifiedAccountState) -> Void) throws {
        var next = state
        mutate(&next)
        let data = try JSONEncoder().encode(next)
        guard data.count <= Self.maxBytes else { throw AccountLedgerError.unreadable }
        do {
            try UpdateFile.write(data, to: folder.appendingPathComponent(Self.stateFileName)) {
                state = next
            }
        } catch {
            throw AccountLedgerError.unreadable
        }
    }

    // MARK: - Single Active Mutating Flow Ownership

    func claimOwner(_ owner: ActiveFlowOwner) throws {
        if let existing = state.activeOwner {
            if existing.kind == owner.kind
                && existing.attemptID == owner.attemptID
                && existing.team == owner.team {
                return
            }
            throw AccountLedgerError.ownerConflict(existing: existing)
        }
        try save { $0.activeOwner = owner }
    }

    func releaseOwner(kind: ActiveFlowKind, attemptID: UUID, team: String) throws {
        guard let existing = state.activeOwner,
              existing.kind == kind,
              existing.attemptID == attemptID,
              existing.team == team else {
            throw AccountLedgerError.notOwner
        }
        try save { $0.activeOwner = nil }
    }

    // MARK: - Shared Publisher Trust & Rollback Floor

    func adoptKeys(_ keys: PublisherKeys) throws {
        do {
            try keys.accepted.follow(state.keys)
        } catch {
            throw AccountLedgerError.rollbackKeys
        }
        try save { st in
            st.keys = keys.accepted
            if let accepted = st.acceptedRelease, !keys.accepted.publishers.contains(accepted.publisher) {
                st.acceptedRelease = nil
            }
        }
    }

    func recordAcceptedRelease(_ release: AcceptedRelease) throws {
        if let prev = state.acceptedRelease {
            if release.sequence < prev.sequence {
                throw AccountLedgerError.staleRelease
            }
            if release.sequence == prev.sequence && release.digest != prev.digest {
                throw AccountLedgerError.conflictingRelease
            }
        }
        try save { $0.acceptedRelease = release }
    }

    // MARK: - Cross-Flow App ID Request Ledger

    /// Persists an App ID registration intent as `.unknown` before invoking an external adapter.
    /// Enforces owner identity, strictly-newer portal evidence, no duplicate open request,
    /// and conservative reserve-all quota checking across ALL flows on the team.
    func reserveAndRecordRequest(
        owner: ActiveFlowOwner,
        identifier: String,
        targetMissingIDs: [String],
        portal: PortalSnapshot,
        at now: Date
    ) throws {
        guard let existingOwner = state.activeOwner,
              existingOwner.kind == owner.kind,
              existingOwner.attemptID == owner.attemptID,
              existingOwner.team == owner.team else {
            throw AccountLedgerError.notOwner
        }

        let team = owner.team
        let lowerID = identifier.lowercased()
        let sameTeamRequests = state.requests.filter { $0.team == team }
        guard portal.isCurrent(team, at: now),
              sameTeamRequests.allSatisfy({ portal.takenAt > max($0.askedAt, $0.checkedAt ?? $0.askedAt) }) else {
            throw AccountLedgerError.portalUnusable
        }

        if openRequests.contains(where: { $0.team == team && $0.identifier.lowercased() == lowerID }) {
            throw AccountLedgerError.requestAlreadyOpen(identifier: identifier)
        }

        if portal.contains(identifier) {
            try save { st in
                st.requests.removeAll { $0.team == team && $0.identifier.lowercased() == lowerID }
            }
            return
        }

        let reservedSet = Set(
            (targetMissingIDs + openRequests.filter { $0.team == team }.map(\.identifier))
                .filter { !portal.contains($0) }
                .map { $0.lowercased() }
        )
        guard let remaining = portal.remaining, remaining >= 0 else {
            throw AccountLedgerError.portalUnusable
        }
        guard reservedSet.count <= remaining else {
            throw AccountLedgerError.notEnoughAppIDs(needed: reservedSet.count, remaining: remaining)
        }

        try save { st in
            st.requests.removeAll { $0.team == team && $0.identifier.lowercased() == lowerID }
            st.requests.append(UpdateJournal.Request(team: team, identifier: identifier, askedAt: now, state: .unknown))
        }
    }

    func markRequestNotSent(team: String, identifier: String) throws {
        let lower = identifier.lowercased()
        try save { st in
            for i in st.requests.indices where st.requests[i].team == team && st.requests[i].identifier.lowercased() == lower {
                st.requests[i].state = .notSent
            }
        }
    }

    func checkRegistrations(portal: PortalSnapshot, at now: Date) throws -> [String] {
        guard !openRequests.isEmpty else { return [] }
        let eligible = openRequests.filter {
            $0.team == portal.team && portal.takenAt > max($0.askedAt, $0.checkedAt ?? $0.askedAt)
        }
        guard portal.isCurrent(portal.team, at: now), !eligible.isEmpty else {
            throw AccountLedgerError.portalUnusable
        }
        let found = eligible.map(\.identifier).filter { portal.contains($0) }
        try save { st in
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
        return found
    }

    // MARK: - Fail-Closed Legacy Migration

    struct LegacySnapshot: Equatable {
        let sourceKind: ActiveFlowKind
        let hasActiveFlow: Bool
        let activeOwner: ActiveFlowOwner?
        let keys: AcceptedKeys?
        let acceptedRelease: AcceptedRelease?
        let requests: [UpdateJournal.Request]
    }

    /// Merges two legacy prototype ledgers strictly fail-closed:
    /// refuses simultaneous active flows, conflicting same-epoch key digests, or conflicting
    /// same-sequence release digests. Merges requests conservatively (`.unknown` wins over `.notSent`).
    static func mergeLegacySnapshots(_ snapshots: [LegacySnapshot]) throws -> UnifiedAccountState {
        var mergedOwner: ActiveFlowOwner?
        var mergedKeys: AcceptedKeys?
        var mergedRelease: AcceptedRelease?
        var mergedRequests: [String: UpdateJournal.Request] = [:]

        for snap in snapshots {
            if snap.hasActiveFlow {
                guard let owner = snap.activeOwner else {
                    throw AccountLedgerError.migrationConflict("active flow missing owner metadata")
                }
                if let existing = mergedOwner, existing != owner {
                    throw AccountLedgerError.migrationConflict("simultaneous active flows cannot be merged")
                }
                mergedOwner = owner
            }

            if let k = snap.keys {
                if let prev = mergedKeys {
                    if k.epoch == prev.epoch && k.digest != prev.digest {
                        throw AccountLedgerError.migrationConflict("conflicting key list digests at epoch \(k.epoch)")
                    }
                    if k.epoch > prev.epoch { mergedKeys = k }
                } else {
                    mergedKeys = k
                }
            }

            if let r = snap.acceptedRelease {
                if let prev = mergedRelease {
                    if r.sequence == prev.sequence && r.digest != prev.digest {
                        throw AccountLedgerError.migrationConflict("conflicting accepted release digests at sequence \(r.sequence)")
                    }
                    if r.sequence > prev.sequence { mergedRelease = r }
                } else {
                    mergedRelease = r
                }
            }

            for req in snap.requests {
                let key = "\(req.team)|\(req.identifier.lowercased())"
                if let existing = mergedRequests[key] {
                    // Preserve .unknown over .notSent; keep earliest askedAt and newest checkedAt.
                    let state: UpdateJournal.Request.State = (existing.state == .unknown || req.state == .unknown) ? .unknown : .notSent
                    let askedAt = min(existing.askedAt, req.askedAt)
                    let checkedAt: Date?
                    switch (existing.checkedAt, req.checkedAt) {
                    case (let a?, let b?): checkedAt = max(a, b)
                    case (let a?, nil): checkedAt = a
                    case (nil, let b?): checkedAt = b
                    case (nil, nil): checkedAt = nil
                    }
                    mergedRequests[key] = UpdateJournal.Request(
                        team: req.team,
                        identifier: existing.state == .unknown ? existing.identifier : req.identifier,
                        askedAt: askedAt,
                        state: state,
                        checks: max(existing.checks, req.checks),
                        checkedAt: checkedAt
                    )
                } else {
                    mergedRequests[key] = req
                }
            }
        }

        // If newest key list revoked the accepted release publisher, clear acceptedRelease.
        if let keys = mergedKeys, let rel = mergedRelease, !keys.publishers.contains(rel.publisher) {
            mergedRelease = nil
        }

        return UnifiedAccountState(
            schema: 1,
            keys: mergedKeys,
            acceptedRelease: mergedRelease,
            activeOwner: mergedOwner,
            requests: mergedRequests.values.sorted { ($0.team, $0.identifier.lowercased()) < ($1.team, $1.identifier.lowercased()) }
        )
    }

    func importMigratedState(_ migrated: UnifiedAccountState) throws {
        guard state.activeOwner == nil, state.requests.isEmpty, state.keys == nil, state.acceptedRelease == nil else {
            throw AccountLedgerError.migrationConflict("target unified ledger is not empty")
        }
        try save { $0 = migrated }
    }
}
