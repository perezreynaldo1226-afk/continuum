import ContinuumCore
import Foundation

/// Plans a renewal opportunity before the recorded expiry, not a guaranteed iOS background execution time.
/// Hosted apps do not consume their own native installation renewal jobs; the host is scheduled separately.
public struct RenewalPlanner: Sendable {
    public let leadTime: TimeInterval

    public init(leadTime: TimeInterval = 48 * 60 * 60) throws {
        guard leadTime.isFinite, leadTime >= 0 else {
            throw EngineError(.renewal, .internalFailure, "Invalid renewal lead time.")
        }
        self.leadTime = leadTime
    }

    public func schedule(apps: [AppRecord], previous: [RenewalJob], now: Date) throws -> [RenewalJob] {
        struct Key: Hashable {
            let app: UUID
            let device: DeviceRecord.ID
        }
        var old: [Key: RenewalJob] = [:]
        for job in previous {
            let key = Key(app: job.app, device: job.device)
            guard job.schema == ContractVersion.current, old[key] == nil else {
                throw EngineError(.renewal, .internalFailure, "Ambiguous or unsupported renewal records.")
            }
            old[key] = job
        }
        var result: [RenewalJob] = []
        var seen = Set<Key>()
        guard Set(apps.map(\.id)).count == apps.count else {
            throw EngineError(.renewal, .identity, "Duplicate application records.")
        }
        for app in apps {
            guard app.schema == ContractVersion.current else {
                throw EngineError(.renewal, .unsupported, "Unsupported application record version.")
            }
            for installation in app.installations {
                let key = Key(app: app.id, device: installation.device)
                guard seen.insert(key).inserted else {
                    throw EngineError(.renewal, .identity, "Duplicate installation for an application and device.")
                }
                guard app.mode == .native else { continue }
                guard case .nativeContainer = installation.data else {
                    throw EngineError(.renewal, .identity, "Native application has inconsistent data ownership.")
                }
                let existing = old[key]
                // An unresolved execution must not be replaced by a newly scheduled retry.
                if let existing, existing.state == .running || existing.state == .failed {
                    result.append(existing)
                    continue
                }
                let expiry = installation.expiresAt
                let valid = expiry.map { $0.timeIntervalSinceReferenceDate.isFinite } == true
                let due = valid ? max(now, expiry!.addingTimeInterval(-leadTime)) : now
                var job = RenewalJob(id: existing?.id ?? UUID(), app: app.id, device: installation.device, due: due)
                if !valid || installation.team?.isEmpty != false || installation.installedIdentifier.isEmpty {
                    job.state = .needsOwner
                    job.lastError = EngineError(.renewal, .profile, "Installation identity or expiry is unknown.")
                }
                result.append(job)
            }
        }
        // Preserve unresolved operations even if an inventory temporarily omits their app.
        let resultIDs = Set(result.map(\.id))
        result += previous.filter { !resultIDs.contains($0.id) && ($0.state == .running || $0.state == .failed) }
        return result.sorted {
            if $0.due != $1.due { return $0.due < $1.due }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
}

/// File-backed local schedule. No account calls, signing, or device mutation.
public actor RenewalEngine: RenewalEngineAPI {
    private let file: URL
    private let planner: RenewalPlanner

    public init(file: URL, planner: RenewalPlanner) {
        self.file = file
        self.planner = planner
    }

    public func jobs() throws -> [RenewalJob] {
        let bytes: Data
        do {
            bytes = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
        let records = try JSONDecoder().decode([RenewalJob].self, from: bytes)
        guard records.allSatisfy({ $0.schema == ContractVersion.current }),
              Set(records.map(\.id)).count == records.count else {
            throw EngineError(.renewal, .internalFailure, "Invalid saved schedule.")
        }
        return records
    }

    @discardableResult
    public func update(apps: [AppRecord], now: Date = Date()) throws -> [RenewalJob] {
        let records = try planner.schedule(apps: apps, previous: jobs(), now: now)
        let bytes = try JSONEncoder().encode(records)
        try bytes.write(to: file, options: .atomic)
        return records
    }
}
