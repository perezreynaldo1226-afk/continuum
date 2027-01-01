import CryptoKit
import Foundation

// One install or update, from a reviewed plan to what the iPhone independently shows. The rules, from
// ENGINEERING_RESEARCH.md section 7 and Setup's own:
// - The owner's yes is for one exact plan (its digest) and is used once.
// - The record says "dispatchRecorded" on disk before the request is sent, and the request is never sent again.
// - Only the iPhone's own inventory, read afterwards, settles the outcome; a tool's exit status is not evidence.
// - An outcome that can't be settled stays "unresolved", and while any operation is open no other may change anything.
// - A damaged or unknown record counts as open, and so does a journal that can't be read.
// - The record on disk is the truth. Every change takes the journal's lock (flock, across processes), reads the record
//   again, refuses a copy that isn't exactly it (a stale copy can't send twice), and writes durably: the file synced,
//   renamed, and its folder synced.
// Device and account work is done by adapters; this file holds no credential, pairing or key, and stores none.

public struct ResourceBudget: Codable, Equatable, Sendable {
    public var appIDs = 0, profiles = 0, certificates = 0, devices = 0
    public init(appIDs: Int = 0, profiles: Int = 0, certificates: Int = 0, devices: Int = 0) {
        (self.appIDs, self.profiles, self.certificates, self.devices) = (appIDs, profiles, certificates, devices)
    }
}

public struct InstallPlan: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case fresh, update }
    public var kind: Kind
    public var device: String                    // An opaque reference to the one chosen device, never shown or logged.
    public var appIdentifier: String
    public var version: String
    public var build: String
    public var packageSHA256: String             // The unsigned package as inspected.
    public var signedSHA256: String?             // Set once signing is reviewed; part of the plan the owner agrees to.
    public var signerSHA256: String              // The certificate's fingerprint.
    public var profiles: [String: String]        // Role: the profile's SHA-256.
    public var budget: ResourceBudget
    public var transportBinding: TransportBinding? // Nil for existing simulated plans; real routes require explicit choice.
    public var signingPolicy: SigningPolicy?       // Nil for legacy/simulated records; required for identity qualification.
    public var refreshBinding: RefreshBinding?      // Exact in-place refresh evidence; nil for ordinary updates.
    public var before: String?                   // For an update: what the iPhone listed for this app beforehand.

    public init(kind: Kind, device: String, appIdentifier: String, version: String, build: String, packageSHA256: String,
                signedSHA256: String?, signerSHA256: String, profiles: [String: String], budget: ResourceBudget, before: String?, signingPolicy: SigningPolicy? = nil, transportBinding: TransportBinding? = nil, refreshBinding: RefreshBinding? = nil) {
        (self.kind, self.device, self.appIdentifier, self.version, self.build) = (kind, device, appIdentifier, version, build)
        (self.packageSHA256, self.signedSHA256, self.signerSHA256, self.profiles) = (packageSHA256, signedSHA256, signerSHA256, profiles)
        (self.budget, self.before) = (budget, before)
        self.signingPolicy = signingPolicy
        self.transportBinding = transportBinding
        self.refreshBinding = refreshBinding
    }

    // Of the plan's canonical JSON (sorted keys): what a yes is bound to.
    public var digest: String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try! e.encode(self)).map { String(format: "%02x", $0) }.joined()
    }
}

public enum OperationState: String, Codable, Sendable, CaseIterable {
    case inspected, reviewed, authorized, staged, dispatchRecorded, awaitingEvidence
    case corroborated, refused, unresolved, withdrawn

    // Nothing was sent, or what was sent is settled.
    public var isClosed: Bool { [.corroborated, .refused, .withdrawn].contains(self) }

    static let next: [OperationState: Set<OperationState>] = [
        .inspected: [.reviewed, .withdrawn],
        .reviewed: [.authorized, .withdrawn],
        .authorized: [.staged, .withdrawn],
        .staged: [.dispatchRecorded, .withdrawn],
        .dispatchRecorded: [.awaitingEvidence, .refused, .unresolved],
        .awaitingEvidence: [.corroborated, .unresolved, .awaitingEvidence],
        .unresolved: [.corroborated, .awaitingEvidence],
        .corroborated: [], .refused: [], .withdrawn: [],
    ]
}

public enum OperationError: Error, Equatable, Sendable {
    case notAllowed(from: OperationState, to: OperationState)
    case consentForAnotherPlan
    case consentAlreadyUsed
    case anotherOperationIsOpen
    case damagedRecord(String)
    case recordNotWritten
    case staleRecord
    case journalUnreadable
    case operationInProgress
    case recordAlreadyExists
    case invalidNewRecord
    case transportNotReady(TransportBlocker)
    case refreshNotReady
}

public struct OperationRecord: Codable, Equatable, Sendable {
    public struct Step: Codable, Equatable, Sendable {
        public let state: OperationState
        public let at: Date
        public let note: String

        // Whole seconds, as the record on disk keeps them.
        init(state: OperationState, at: Date, note: String) {
            (self.state, self.at, self.note) = (state, Date(timeIntervalSince1970: at.timeIntervalSince1970.rounded(.down)), note)
        }
    }

    public static let schema = 1
    public var schema = OperationRecord.schema
    public let id: UUID
    public let plan: InstallPlan
    public let planDigest: String
    public internal(set) var revision = 0       // Advances on every write and at least once per transition.
    public private(set) var state: OperationState
    public private(set) var consentDigest: String?
    public private(set) var consentUsed = false
    public private(set) var steps: [Step]

    public init(plan: InstallPlan, at: Date = Date()) {
        id = UUID()
        self.plan = plan
        planDigest = plan.digest
        state = .inspected
        steps = [Step(state: .inspected, at: at, note: "")]
    }

    mutating func move(to next: OperationState, note: String = "", at: Date = Date()) throws {
        guard OperationState.next[state]?.contains(next) == true else { throw OperationError.notAllowed(from: state, to: next) }
        state = next
        steps.append(Step(state: next, at: at, note: note))
    }

    // The owner's yes, for the plan with this digest.
    mutating func authorize(digest: String) throws {
        guard digest == planDigest, plan.digest == planDigest else { throw OperationError.consentForAnotherPlan }
        guard consentDigest == nil else { throw OperationError.consentAlreadyUsed }
        try move(to: .authorized)
        consentDigest = digest
    }

    // What every record read from disk must satisfy.
    var isConsistent: Bool {
        guard schema == OperationRecord.schema, plan.digest == planDigest, let first = steps.first, first.state == .inspected,
              steps.last?.state == state, revision >= steps.count - 1 else { return false }
        for (a, b) in zip(steps, steps.dropFirst()) where OperationState.next[a.state]?.contains(b.state) != true { return false }
        let states = Set(steps.map(\.state))
        if states.contains(.authorized) {
            guard consentDigest == planDigest else { return false }
        } else if consentDigest != nil || consentUsed {
            return false
        }
        if states.contains(.staged), !consentUsed { return false }
        return true
    }

    mutating func useConsent() throws {
        guard consentDigest == planDigest else { throw OperationError.consentForAnotherPlan }
        guard !consentUsed else { throw OperationError.consentAlreadyUsed }
        consentUsed = true
    }
}

// One file per operation in a private folder (0700), each written whole (0600), synced, renamed into place, and the
// folder synced. All changes go through `create` and `update`, under the journal's lock.
public struct OperationJournal: Sendable {
    public let folder: URL

    public init(folder: URL) throws {
        self.folder = folder
        let fm = FileManager.default
        if !fm.fileExists(atPath: folder.path) {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    }

    func url(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }

    // The journal's lock, held for `body`: one change at a time, in this process and any other.
    func locked<T>(_ body: () throws -> T) throws -> T {
        let fd = Darwin.open(folder.appendingPathComponent(".lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw OperationError.journalUnreadable }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw OperationError.journalUnreadable }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    // Separate nonblocking execution lease: held across staging, send, and settlement.
    // The short journal lock is nested inside this lease, never the reverse. Closing the descriptor
    // (including on process death) releases the lease; the durable record still prevents replay.
    func withExecutionLease<T>(_ body: () throws -> T) throws -> T {
        let fd = Darwin.open(folder.appendingPathComponent(".execution-lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw OperationError.journalUnreadable }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw OperationError.operationInProgress }
            throw OperationError.journalUnreadable
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    // A new record, only while nothing else is open.
    public func create(_ record: OperationRecord) throws {
        try locked {
            guard record.isConsistent, record.state == .inspected, record.steps.count == 1,
                  record.revision == 0, record.consentDigest == nil, !record.consentUsed else { throw OperationError.invalidNewRecord }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { throw OperationError.journalUnreadable }
            guard !names.contains(url(record.id).lastPathComponent) else { throw OperationError.recordAlreadyExists }
            guard open.isEmpty else { throw OperationError.anotherOperationIsOpen }
            try write(record)
        }
    }

    // `change` applied to the record as it is on disk, if `copy` is exactly that record; written with the next revision.
    func update(_ copy: OperationRecord, _ change: (inout OperationRecord) throws -> Void) throws -> OperationRecord {
        try locked {
            guard let disk = try? read(copy.id).get() else { throw OperationError.damagedRecord(copy.id.uuidString) }
            guard disk == copy else { throw OperationError.staleRecord }
            var next = disk
            try change(&next)
            guard next.id == disk.id, next.plan == disk.plan, next.planDigest == disk.planDigest,
                  next.steps.starts(with: disk.steps) else { throw OperationError.staleRecord }
            // A recovery can atomically record awaitingEvidence and corroborated.
            // Preserve the history lower bound even for multi-transition writes.
            let advance = max(1, next.steps.count - disk.steps.count)
            guard disk.revision <= Int.max - advance else { throw OperationError.staleRecord }
            next.revision = disk.revision + advance
            guard next.isConsistent else { throw OperationError.damagedRecord(copy.id.uuidString) }
            try write(next)
            return next
        }
    }

    func write(_ record: OperationRecord) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted]
        e.dateEncodingStrategy = .iso8601
        let temp = folder.appendingPathComponent(".\(record.id.uuidString).\(UUID().uuidString).tmp")
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw OperationError.recordNotWritten }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: try e.encode(record))
            try handle.synchronize()
            try handle.close()
            guard Darwin.rename(temp.path, url(record.id).path) == 0 else { throw OperationError.recordNotWritten }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw OperationError.recordNotWritten
        }
        let dir = Darwin.open(folder.path, O_RDONLY | O_CLOEXEC)
        guard dir >= 0 else { throw OperationError.recordNotWritten }
        defer { Darwin.close(dir) }
        guard fsync(dir) == 0 else { throw OperationError.recordNotWritten }
    }

    func read(_ id: UUID) -> Result<OperationRecord, OperationError> { read(name: id.uuidString + ".json") }

    func read(name: String) -> Result<OperationRecord, OperationError> {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
              let r = try? d.decode(OperationRecord.self, from: data), r.isConsistent,
              name == r.id.uuidString + ".json" else { return .failure(.damagedRecord(name)) }
        return .success(r)
    }

    // Every record; one that can't be read is damaged, and a folder that can't be listed is one damaged entry.
    public func all() -> [Result<OperationRecord, OperationError>] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [.failure(.journalUnreadable)] }
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted().map { read(name: $0) }
    }

    public var open: [Result<OperationRecord, OperationError>] {
        all().filter { if case let .success(r) = $0 { return !r.state.isClosed }; return true }
    }
}

// What a device adapter answers. A refusal is iOS saying no before anything changed; anything else is unknown.
public enum SubmitResult: Equatable, Sendable { case accepted, refused(String), unknown(String) }
public enum Reconciliation: Equatable, Sendable { case matchesPlan, unchanged, different, unknown }

public protocol InstallAdapter: Sendable {
    func stageAndVerify(_ plan: InstallPlan) throws -> Bool       // Uploaded bytes read back equal to the signed ones.
    func submitOnce(_ plan: InstallPlan) -> SubmitResult
    func reconcile(_ plan: InstallPlan) -> Reconciliation         // The iPhone's own inventory, read afresh.
}

public struct OperationCoordinator: Sendable {
    public let journal: OperationJournal
    public let adapter: InstallAdapter

    public init(journal: OperationJournal, adapter: InstallAdapter) {
        self.journal = journal
        self.adapter = adapter
    }

    public func begin(_ plan: InstallPlan) throws -> OperationRecord {
        let r = OperationRecord(plan: plan)
        try journal.withExecutionLease { try journal.create(r) }
        return r
    }

    public func review(_ r: inout OperationRecord) throws { r = try journal.update(r) { try $0.move(to: .reviewed) } }

    public func authorize(_ r: inout OperationRecord, digest: String) throws { r = try journal.update(r) { try $0.authorize(digest: digest) } }

    public func withdraw(_ r: inout OperationRecord) throws {
        try journal.withExecutionLease { r = try journal.update(r) { try $0.move(to: .withdrawn) } }
    }

    // Claim the yes, stage, record the dispatch, send once, then look. Returns the state it ends in.
    public func run(_ r: inout OperationRecord) throws -> OperationState {
        try journal.withExecutionLease { try runWhileLeased(&r) }
    }

    private func runWhileLeased(_ r: inout OperationRecord) throws -> OperationState {
        // Validate the current persisted copy before asking a route adapter for
        // fresh read-only evidence. Legacy simulation remains unchanged.
        if r.plan.transportBinding != nil || r.plan.refreshBinding != nil {
            let copy = r
            try journal.locked {
                guard try journal.read(copy.id).get() == copy else { throw OperationError.staleRecord }
                guard copy.state == .authorized, !copy.consentUsed else { throw OperationError.consentAlreadyUsed }
                guard journal.open.allSatisfy({ (try? $0.get().id) == copy.id }) else { throw OperationError.anotherOperationIsOpen }
            }
            try requireRoute(r.plan)
            try requireRefresh(r.plan)
        }
        // The claim: under the lock, from the record on disk, with no other operation open. A second claim finds the
        // yes used, or the copy stale, and stops.
        r = try journal.update(r) { disk in
            guard disk.state == .authorized else { throw OperationError.notAllowed(from: disk.state, to: .staged) }
            guard journal.open.allSatisfy({ (try? $0.get().id) == disk.id }) else { throw OperationError.anotherOperationIsOpen }
            try disk.useConsent()
        }
        guard (try? adapter.stageAndVerify(r.plan)) == true else {
            r = try journal.update(r) { try $0.move(to: .withdrawn, note: "staging failed; nothing was sent") }
            return r.state
        }
        // A changed/stale route after upload must not send an install request.
        // The adapter must enforce this same session at actual dispatch too.
        do { try requireRoute(r.plan); try requireRefresh(r.plan) } catch {
            r = try journal.update(r) { try $0.move(to: .withdrawn, note: "selected route or refresh evidence no longer ready; nothing was sent") }
            return r.state
        }
        // On disk, synced, before the request exists. If this throws, nothing is sent.
        r = try journal.update(r) { try $0.move(to: .staged); try $0.move(to: .dispatchRecorded) }
        let result = adapter.submitOnce(r.plan)
        r = try journal.update(r) { disk in
            switch result {
            case let .refused(why): try disk.move(to: .refused, note: why)
            case .accepted: try disk.move(to: .awaitingEvidence, note: "the tool reported acceptance")
            case let .unknown(why): try disk.move(to: .awaitingEvidence, note: why)
            }
        }
        if r.state == .awaitingEvidence { return try settleWhileLeased(&r) }
        return r.state
    }

    private func requireRefresh(_ plan: InstallPlan) throws {
        guard plan.refreshBinding != nil else { return }
        guard plan.kind == .update, plan.transportBinding != nil,
              let provider = adapter as? RefreshPreflightProviding else { throw OperationError.refreshNotReady }
        do { try provider.refreshPreflight(plan) } catch { throw OperationError.refreshNotReady }
    }

    private func requireRoute(_ plan: InstallPlan) throws {
        guard plan.transportBinding != nil else { return }
        guard let provider = adapter as? RouteObservationProviding, let observation = provider.observeRoute(for: plan) else {
            throw OperationError.transportNotReady(.missingObservation)
        }
        if case let .blocked(reason) = TransportGate.evaluate(plan: plan, observation: observation, now: Date()) {
            throw OperationError.transportNotReady(reason)
        }
    }

    // Reads the iPhone again; never sends. Also the way on after an interruption that left `dispatchRecorded`.
    public func settle(_ r: inout OperationRecord) throws -> OperationState {
        try journal.withExecutionLease { try settleWhileLeased(&r) }
    }

    private func settleWhileLeased(_ r: inout OperationRecord) throws -> OperationState {
        // Validate on disk before invoking even the read-only adapter.
        let copy = r
        try journal.locked {
            guard try journal.read(copy.id).get() == copy else { throw OperationError.staleRecord }
            guard journal.open.allSatisfy({ (try? $0.get().id) == copy.id }) else { throw OperationError.anotherOperationIsOpen }
        }
        guard [.dispatchRecorded, .awaitingEvidence, .unresolved].contains(r.state) else {
            throw OperationError.notAllowed(from: r.state, to: .corroborated)
        }
        try requireRoute(r.plan)
        // Do not re-check the old inventory after dispatch: it should have
        // changed. Require a refresh-aware adapter for post-install evidence.
        if r.plan.refreshBinding != nil, !(adapter is RefreshPreflightProviding) { throw OperationError.refreshNotReady }
        let found = adapter.reconcile(r.plan)
        r = try journal.update(r) { disk in
            if disk.state == .dispatchRecorded { try disk.move(to: .awaitingEvidence, note: "after an interruption; nothing was sent again") }
            switch found {
            case .matchesPlan: try disk.move(to: .corroborated)
            case .unchanged, .different:
                if disk.state != .unresolved { try disk.move(to: .unresolved, note: "the iPhone doesn't show the planned app") }
            case .unknown:
                if disk.state == .awaitingEvidence { try disk.move(to: .awaitingEvidence, note: "no answer yet") }
            }
        }
        return r.state
    }
}
