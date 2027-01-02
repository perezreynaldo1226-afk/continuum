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
        guard Set(previous.map(\.id)).count == previous.count else {
            throw EngineError(.renewal, .internalFailure, "Duplicate renewal job identifiers.")
        }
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
                if let existing, existing.state == .running || existing.state == .failed || existing.state == .done {
                    result.append(existing)
                    continue
                }
                let expiry = installation.expiresAt
                let valid = expiry.map { $0.timeIntervalSinceReferenceDate.isFinite } == true
                let due = expiry.flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? $0.addingTimeInterval(-leadTime) : nil } ?? now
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
        result += previous.filter { !resultIDs.contains($0.id) && ($0.state == .running || $0.state == .failed || $0.state == .done) }
        return result.sorted {
            if $0.due != $1.due { return $0.due < $1.due }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
}

/// Durable metadata about a single proposed refresh. Never contains credentials or app data.
public struct RenewalAttempt: Codable, Equatable, Sendable {
    public let job: UUID
    public let plan: UUID
    public let artifact: PackageDigest
    public let installedIdentifiers: [String]
    public let priorExpiry: Date
    public let startedAt: Date
    public var outcome: InstallReceipt.Outcome?
    public var newExpiry: Date?
}

/// File-backed planning and reconciliation journal. No account, signing, transport or
/// device mutation; only a qualified adapter may eventually supply authoritative receipts.
public actor RenewalEngine: RenewalEngineAPI {
    public static let capabilities: [EngineCapability] = [
        EngineCapability(.renewal, "schedule renewals", .simulated, "Plans and reconciles durable renewal jobs from authoritative receipts."),
        EngineCapability(.renewal, "signed update verification", .macOnly, "Verifies Ed25519 keys, manifests, and SHA-256 artifacts in tests; builds for iOS."),
        EngineCapability(.renewal, "live background renewal", .unavailable, "Needs persisted Apple session and physical install dispatch."),
    ]

    private struct Ledger: Codable {
        var schema = 1
        var jobs: [RenewalJob] = []
        var attempts: [RenewalAttempt] = []
    }
    private let file: URL
    private let planner: RenewalPlanner

    public init(file: URL, planner: RenewalPlanner) {
        self.file = file
        self.planner = planner
    }

    private func load() throws -> Ledger {
        let bytes: Data
        do { bytes = try Data(contentsOf: file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return Ledger() }
        let decoder = JSONDecoder()
        let ledger: Ledger
        if let legacy = try? decoder.decode([RenewalJob].self, from: bytes) {
            ledger = Ledger(jobs: legacy)
        } else {
            ledger = try decoder.decode(Ledger.self, from: bytes)
        }
        guard ledger.schema == 1, ledger.jobs.allSatisfy({ $0.schema == ContractVersion.current }),
              Set(ledger.jobs.map(\.id)).count == ledger.jobs.count,
              Set(ledger.attempts.map(\.plan)).count == ledger.attempts.count,
              Set(ledger.attempts.map(\.job)).count == ledger.attempts.count else {
            throw EngineError(.renewal, .internalFailure, "Invalid saved schedule.")
        }
        return ledger
    }

    private func save(_ ledger: Ledger) throws {
        let bytes = try JSONEncoder().encode(ledger)
        #if os(iOS)
        try bytes.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try bytes.write(to: file, options: .atomic)
        #endif
    }

    public func jobs() throws -> [RenewalJob] { try load().jobs }
    public func attempts() throws -> [RenewalAttempt] { try load().attempts }

    @discardableResult
    public func update(apps: [AppRecord], now: Date = Date()) throws -> [RenewalJob] {
        var ledger = try load()
        // Completion is not grounds for another round until inventory has the
        // confirmed new expiry; give the next cycle its own job identifier.
        let finished = Set(ledger.jobs.filter { job in
            guard job.state == .done,
                  let attempt = ledger.attempts.first(where: { $0.job == job.id }),
                  attempt.outcome == .confirmed, let expiry = attempt.newExpiry,
                  let app = apps.first(where: { $0.id == job.app }),
                  let installation = app.installations.first(where: { $0.device == job.device }) else { return false }
            return installation.expiresAt == expiry && installation.installedIdentifier == attempt.installedIdentifiers.first
        }.map(\.id))
        let previous = ledger.jobs.filter { !finished.contains($0.id) }
        ledger.jobs = try planner.schedule(apps: apps, previous: previous, now: now)
        try save(ledger)
        return ledger.jobs
    }

    /// Record intent before a future qualified adapter is called; a crash leaves
    /// the outcome unresolved. This method does not call an adapter.
    public func begin(job id: UUID, plan: InstallPlan, current: Installation, now: Date) throws {
        var ledger = try load()
        guard let index = ledger.jobs.firstIndex(where: { $0.id == id }),
              ledger.jobs[index].state == .scheduled,
              ledger.jobs[index].app == plan.app, ledger.jobs[index].device == plan.device,
              plan.schema == ContractVersion.current, plan.mode == .native, plan.replacesExisting,
              current.device == plan.device, current.team == plan.identity?.team,
              current.team?.isEmpty == false,
              !ledger.attempts.contains(where: { $0.plan == plan.id || $0.job == id }),
              let digest = plan.signedPackage, digest.size > 0,
              plan.transport != nil,
              let expiry = current.expiresAt, expiry.timeIntervalSinceReferenceDate.isFinite,
              plan.parts.filter({ $0.path.isEmpty }).count == 1,
              let root = plan.parts.first(where: { $0.path.isEmpty }),
              root.installedIdentifier == current.installedIdentifier else {
            throw EngineError(.renewal, .identity, "Renewal intent does not match a scheduled existing installation.")
        }
        let identifiers = [root.installedIdentifier] + plan.parts.filter { !$0.path.isEmpty }.map(\.installedIdentifier)
        guard Set(identifiers).count == identifiers.count, identifiers.allSatisfy({ !$0.isEmpty }) else {
            throw EngineError(.renewal, .identity, "Renewal identifiers are ambiguous.")
        }
        ledger.attempts.append(RenewalAttempt(job: id, plan: plan.id, artifact: digest, installedIdentifiers: identifiers,
                                             priorExpiry: expiry, startedAt: now))
        ledger.jobs[index].state = .running
        ledger.jobs[index].lastError = nil
        try save(ledger)
    }

    /// Reconcile an already recorded intent. Nil/unknown outcomes cannot be retried.
    /// For this first controlled fixture, confirmation requires continuity evidence;
    /// a command exit or unchanged identifier alone is insufficient.
    public func reconcile(job id: UUID, receipt: InstallReceipt, evidence: DataEvidence? = nil) throws {
        var ledger = try load()
        guard let ji = ledger.jobs.firstIndex(where: { $0.id == id }),
              let ai = ledger.attempts.firstIndex(where: { $0.job == id }),
              ledger.jobs[ji].state == .running || ledger.jobs[ji].state == .failed,
              ledger.attempts[ai].outcome == nil || ledger.attempts[ai].outcome == .unknown,
              receipt.schema == ContractVersion.current, receipt.plan == ledger.attempts[ai].plan,
              receipt.sent == ledger.attempts[ai].artifact,
              receipt.completedAt >= ledger.attempts[ai].startedAt else {
            throw EngineError(.renewal, .identity, "Receipt does not match the unresolved renewal intent.")
        }
        switch receipt.outcome ?? .unknown {
        case .notDispatched:
            ledger.attempts[ai].outcome = .notDispatched
            ledger.jobs[ji].state = .failed
            ledger.jobs[ji].lastError = EngineError(.renewal, .interrupted, "Not dispatched; eligible for explicit retry.")
        case .unknown:
            ledger.attempts[ai].outcome = .unknown
            ledger.jobs[ji].state = .failed
            ledger.jobs[ji].lastError = EngineError(.renewal, .interrupted, "Outcome unknown; reconcile before retry.")
        case .confirmed:
            guard Set(receipt.readBack) == Set(ledger.attempts[ai].installedIdentifiers),
                  receipt.readBack.count == ledger.attempts[ai].installedIdentifiers.count,
                  let expiry = receipt.profileExpiry, expiry.timeIntervalSinceReferenceDate.isFinite,
                  expiry > ledger.attempts[ai].priorExpiry, expiry > receipt.completedAt,
                  let evidence, evidence.kept, !evidence.tokenAfter.isEmpty,
                  let before = evidence.countBefore, before >= 1,
                  evidence.readAt >= receipt.completedAt else {
                throw EngineError(.renewal, .profile, "Confirmation requires matching identities, newer expiry and continuity evidence.")
            }
            ledger.attempts[ai].outcome = .confirmed
            ledger.attempts[ai].newExpiry = expiry
            ledger.jobs[ji].state = .done
            ledger.jobs[ji].lastError = nil
        }
        try save(ledger)
    }

    /// Explicitly requeue a confirmed-not-dispatched operation with a fresh job ID;
    /// retain the prior attempt as history so an old receipt cannot be reused.
    public func retry(job id: UUID, now: Date) throws {
        var ledger = try load()
        guard let index = ledger.jobs.firstIndex(where: { $0.id == id }),
              ledger.jobs[index].state == .failed,
              ledger.attempts.first(where: { $0.job == id })?.outcome == .notDispatched else {
            throw EngineError(.renewal, .needsOwner, "Only a confirmed-not-dispatched renewal can be retried.")
        }
        let old = ledger.jobs[index]
        ledger.jobs[index] = RenewalJob(app: old.app, device: old.device, due: now)
        try save(ledger)
    }

    /// Owner-visible removal of an inactive job; don't erase a potentially
    /// dispatched operation. Attempt history remains in the ledger.
    public func retire(job id: UUID) throws {
        var ledger = try load()
        guard let index = ledger.jobs.firstIndex(where: { $0.id == id }) else {
            throw EngineError(.renewal, .needsOwner, "No such renewal job.")
        }
        let job = ledger.jobs[index]
        let outcome = ledger.attempts.first(where: { $0.job == id })?.outcome
        guard job.state == .scheduled || job.state == .needsOwner ||
              (job.state == .failed && outcome == .notDispatched) || (job.state == .done && outcome == .confirmed) else {
            throw EngineError(.renewal, .needsOwner, "Unresolved renewal must be reconciled before retirement.")
        }
        ledger.jobs.remove(at: index)
        try save(ledger)
    }
}
