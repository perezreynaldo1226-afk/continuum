#if os(macOS)
import ContinuumCore
import Foundation
import LibraryEngine
import RenewalEngine

public struct MacRenewalScheduleSnapshot: Sendable {
    public let jobs: [RenewalJob]
    public let names: [UUID: String]
}

public enum MacFixtureScheduleResult: Sendable {
    case sourceNotInLibrary
    case recorded(MacRenewalScheduleSnapshot)
    case savedSchedulePending
}

/// Connects the supervised fixture's verified catalog record to the existing planner.
/// A schedule is a local reminder, never an install authorization. Both operations
/// remain separate durable writes; a failed schedule write can be rebuilt from
/// the catalog, including after restart without contacting the device or Apple.
public actor MacRenewalSchedule {
    private let catalog: AppCatalogStore
    private let engine: RenewalEngine
    private var busy = false

    public init(catalog: AppCatalogStore, engine: RenewalEngine) {
        self.catalog = catalog
        self.engine = engine
    }

    public func read() async throws -> MacRenewalScheduleSnapshot {
        guard !busy else { throw Self.busyError() }
        busy = true
        defer { busy = false }
        let entries = try await catalog.entries()
        return try await snapshot(entries: entries, rebuild: false, now: Date())
    }

    public func rebuild(now: Date = Date()) async throws -> MacRenewalScheduleSnapshot {
        guard !busy else { throw Self.busyError() }
        busy = true
        defer { busy = false }
        let entries = try await catalog.entries()
        return try await snapshot(entries: entries, rebuild: true, now: now)
    }

    public func record(_ verified: MacVerifiedFixtureInstallation, now: Date = Date()) async throws -> MacFixtureScheduleResult {
        guard !busy else { throw Self.busyError() }
        busy = true
        defer { busy = false }
        guard let entry = try await catalog.entry(bundleIdentifier: verified.originalIdentifier),
              entry.record.bundleIdentifier == verified.originalIdentifier,
              entry.record.mode == .native, entry.record.source == verified.source else { return .sourceNotInLibrary }
        let installation = verified.installation
        guard let expiry = installation.expiresAt, expiry.timeIntervalSinceReferenceDate.isFinite, expiry > now,
              installation.installedAt <= now,
              case .nativeContainer = installation.data, installation.team?.isEmpty == false,
              let evidence = installation.dataEvidence, evidence.readAt >= installation.installedAt,
              evidence.readAt <= now, evidence.countAfter > 0, UUID(uuidString: evidence.tokenAfter) != nil else {
            throw Self.invalidEvidence()
        }

        let matches = entry.record.installations.filter { $0.device == installation.device }
        guard matches.count <= 1 else { throw Self.invalidEvidence() }
        if let previous = matches.first {
            guard previous.installedIdentifier == installation.installedIdentifier,
                  previous.team == installation.team, previous.data == installation.data,
                  installation.installedAt >= previous.installedAt,
                  previous.expiresAt.map({ expiry >= $0 }) ?? true else {
                throw Self.invalidEvidence()
            }
            if let prior = previous.dataEvidence {
                guard evidence.tokenAfter == prior.tokenAfter, evidence.readAt >= prior.readAt,
                      evidence.countAfter >= prior.countAfter else { throw Self.invalidEvidence() }
                if installation.installedAt > previous.installedAt {
                    guard evidence.kept, evidence.countAfter > prior.countAfter else { throw Self.invalidEvidence() }
                }
            }
        }
        try await catalog.recordInstallation(installation, for: entry.id, at: now, expectedSource: verified.source)
        do {
            let entries = try await catalog.entries()
            return .recorded(try await snapshot(entries: entries, rebuild: true, now: now))
        } catch {
            // The catalog write succeeded. Do not ask the owner to reinstall.
            return .savedSchedulePending
        }
    }

    private func snapshot(entries: [CatalogEntry], rebuild: Bool, now: Date) async throws -> MacRenewalScheduleSnapshot {
        var names: [UUID: String] = [:]
        for entry in entries {
            guard names.updateValue(entry.record.name, forKey: entry.id) == nil else { throw Self.invalidEvidence() }
        }
        let jobs: [RenewalJob]
        if rebuild {
            // A fresh empty library needs no journal file or directory yet.
            if entries.isEmpty {
                let existing = try await engine.jobs()
                if existing.isEmpty { return MacRenewalScheduleSnapshot(jobs: [], names: names) }
            }
            jobs = try await engine.update(apps: entries.map(\.record), now: now)
        } else {
            jobs = try await engine.jobs()
        }
        return MacRenewalScheduleSnapshot(jobs: jobs, names: names)
    }

    private static func busyError() -> EngineError {
        EngineError(.renewal, .needsOwner, "A local renewal schedule operation is already running.")
    }

    private static func invalidEvidence() -> EngineError {
        EngineError(.renewal, .identity, "Fixture evidence is expired, inconsistent or older than the saved installation.")
    }
}
#endif
