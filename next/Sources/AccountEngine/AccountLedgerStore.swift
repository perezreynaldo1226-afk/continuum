// Continuum Next — AccountEngine: Durable App ID request & reservation ledger.
// Adapted from the App ID accounting half of `qualification/phase4/AccountLedger.swift`
// (release anti-rollback & key-epoch trust remain exclusively in `RenewalEngine.UpdateStateStore`).

import ContinuumCore
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Thrown by a portal registration closure when the request certainly never left the device.
public struct AppIDRequestNotSent: Error, Equatable, Sendable {
    public init() {}
}

public struct AppIDRequest: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case unknown, notSent }

    public let team: String
    public let identifier: String
    public let askedAt: Date
    public var state: State
    public var checks: Int
    public var checkedAt: Date?

    public init(
        team: String,
        identifier: String,
        askedAt: Date,
        state: State = .unknown,
        checks: Int = 0,
        checkedAt: Date? = nil
    ) {
        self.team = team
        self.identifier = identifier
        self.askedAt = askedAt
        self.state = state
        self.checks = checks
        self.checkedAt = checkedAt
    }

    /// Exponential backoff (60s, 120s, ..., capped at 6h) for polling unsettled App ID requests.
    public var checkAgainAt: Date {
        checkedAt.map { $0.addingTimeInterval(min(60 * pow(2, Double(max(checks - 1, 0))), 21_600)) } ?? askedAt
    }

    public func isFor(_ identifier: String, _ team: String) -> Bool {
        self.team == team && self.identifier.lowercased() == identifier.lowercased()
    }
}

public actor AccountLedgerStore {
    public enum Flow: String, Codable, Sendable { case install, update, renewal }

    private struct Found: Codable {
        let team: String
        let identifier: String
        let seenAt: Date

        func isFor(_ identifier: String, _ team: String) -> Bool {
            self.team == team && self.identifier.lowercased() == identifier.lowercased()
        }
    }

    private struct Plan: Codable, Equatable {
        let flow: Flow
        let attempt: UUID
        let team: String
        let identifiers: [String]
    }

    private struct Record: Codable {
        var schema = ContractVersion.current
        var requests: [AppIDRequest] = []
        var found: [Found] = []
        var plans: [Plan] = []
    }

    public static let maxBytes = 1024 * 1024
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    private func load() throws -> Record {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return Record() }
        let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw AccountError.unreadable }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1 else {
            throw AccountError.unreadable
        }
        guard info.st_size >= 0, info.st_size <= off_t(Self.maxBytes) else {
            throw AccountError.tooLarge
        }

        let expected = Int(info.st_size)
        var data = Data()
        data.reserveCapacity(expected)
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count < expected {
            let toRead = min(buffer.count, expected - data.count)
            let count = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, toRead, off_t(data.count)) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw AccountError.unreadable }
            data.append(contentsOf: buffer[..<count])
        }

        guard let decoded = try? JSONDecoder().decode(Record.self, from: data),
              decoded.schema == ContractVersion.current else {
            throw AccountError.unreadable
        }
        return decoded
    }

    private func save(_ record: Record) throws {
        let data = try JSONEncoder().encode(record)
        guard data.count <= Self.maxBytes else { throw AccountError.tooLarge }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: fileURL, options: .atomic)
        #endif
    }

    public func openRequests() throws -> [AppIDRequest] {
        try load().requests.filter { $0.state == .unknown }
    }

    public func allRequests() throws -> [AppIDRequest] {
        try load().requests
    }

    public func beginPlan(_ flow: Flow, attempt: UUID, team: String, identifiers: [String]) throws {
        var record = try load()
        record.plans.removeAll { $0.flow == flow }
        record.plans.append(Plan(flow: flow, attempt: attempt, team: team, identifiers: identifiers))
        try save(record)
    }

    public func keepPlan(of flow: Flow, only attempt: UUID?) throws {
        var record = try load()
        guard record.plans.contains(where: { $0.flow == flow && $0.attempt != attempt }) else { return }
        record.plans.removeAll { $0.flow == flow && $0.attempt != attempt }
        try save(record)
    }

    public func reservations(besides flow: Flow) throws -> [AppIDRequest] {
        let record = try load()
        let open = record.requests.filter { $0.state == .unknown }
        let extra = record.plans.filter { $0.flow != flow }.flatMap { plan in
            plan.identifiers.filter { name in
                !open.contains(where: { $0.isFor(name, plan.team) })
                    && !record.found.contains(where: { $0.isFor(name, plan.team) })
            }
            .map { AppIDRequest(team: plan.team, identifier: $0, askedAt: .distantPast, state: .notSent) }
        }
        return open + extra
    }

    private func isNewer(_ portal: PortalSnapshot, in record: Record) -> Bool {
        record.requests.allSatisfy {
            $0.team != portal.team || portal.takenAt > max($0.askedAt, $0.checkedAt ?? $0.askedAt)
        }
    }

    /// Checks `portal` and registers `identifier` if absent, recording `.unknown` before
    /// dispatching `ask` so an uncertain failure is never retried automatically.
    public func register(
        _ identifier: String,
        for flow: Flow,
        attempt: UUID,
        team: String,
        wanted: [String],
        at now: Date,
        portal: PortalSnapshot,
        ask: (String) async throws -> Void
    ) async throws -> Bool {
        var record = try load()
        guard let place = record.plans.firstIndex(where: {
            $0.flow == flow && $0.attempt == attempt && $0.team == team
        }),
        record.plans[place].identifiers.contains(identifier),
        !record.requests.contains(where: { $0.state == .unknown && $0.isFor(identifier, team) }) else {
            throw AccountError.wrongStep
        }

        guard portal.isCurrent(team, at: now), isNewer(portal, in: record) else {
            throw AccountError.portalUnusable
        }
        if portal.contains(identifier) {
            Self.settle([identifier], portal: portal, record: &record)
            try save(record)
            return true
        }
        guard record.found.allSatisfy({
            $0.team != team || portal.contains($0.identifier) || portal.takenAt > $0.seenAt
        }) else {
            throw AccountError.portalUnusable
        }

        let open = record.requests.filter { $0.state == .unknown }
        let earlier = record.plans[..<place].filter { $0.team == team }.flatMap(\.identifiers)
        let all = [identifier] + wanted + earlier + open.filter { $0.team == team }.map(\.identifier)
        guard let remaining = portal.remaining,
              Set(all.filter { !portal.contains($0) }.map { $0.lowercased() }).count <= remaining else {
            throw AccountError.notEnoughAppIDs
        }

        record.requests.removeAll { $0.isFor(identifier, team) }
        record.found.removeAll { $0.isFor(identifier, team) }
        record.requests.append(AppIDRequest(team: team, identifier: identifier, askedAt: now, state: .unknown))
        try save(record)

        do {
            try await ask(identifier)
        } catch is AppIDRequestNotSent {
            var updated = try load()
            for index in updated.requests.indices where updated.requests[index].isFor(identifier, team) {
                updated.requests[index].state = .notSent
            }
            try save(updated)
            throw AppIDRequestNotSent()
        }
        return false
    }

    public func checkRequests(portal: PortalSnapshot, at now: Date) throws -> [String] {
        var record = try load()
        let openAll = record.requests.filter { $0.state == .unknown }
        guard !openAll.isEmpty else { throw AccountError.wrongStep }
        let openForTeam = openAll.filter {
            $0.team == portal.team && portal.takenAt > ($0.checkedAt ?? $0.askedAt)
        }
        guard portal.isCurrent(portal.team, at: now), !openForTeam.isEmpty else {
            throw AccountError.portalUnusable
        }
        let found = openForTeam.map(\.identifier).filter(portal.contains)
        Self.settle(found, portal: portal, record: &record)
        for index in record.requests.indices where openForTeam.contains(record.requests[index]) {
            record.requests[index].checks += 1
            record.requests[index].checkedAt = portal.takenAt
        }
        try save(record)
        return found
    }

    private static func settle(_ identifiers: [String], portal: PortalSnapshot, record: inout Record) {
        for identifier in identifiers {
            let seenAt = record.found.filter { $0.isFor(identifier, portal.team) }.map(\.seenAt).max() ?? portal.takenAt
            record.requests.removeAll { $0.isFor(identifier, portal.team) }
            record.found.removeAll { $0.isFor(identifier, portal.team) }
            record.found.append(Found(team: portal.team, identifier: identifier, seenAt: max(seenAt, portal.takenAt)))
        }
    }
}
