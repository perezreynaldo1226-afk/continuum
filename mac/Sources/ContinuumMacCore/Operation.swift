import CryptoKit
import Foundation

// One install or update, from a reviewed plan to what the iPhone independently shows. The rules, from
// ENGINEERING_RESEARCH.md section 7 and Setup's own:
// - The owner's yes is for one exact plan (its digest) and is used once.
// - The record says "dispatchRecorded" on disk before the request is sent, and the request is never sent again.
// - Only the iPhone's own inventory, read afterwards, settles the outcome; a tool's exit status is not evidence.
// - An outcome that can't be settled stays "unresolved", and while any operation is open no other may change anything.
// - A damaged or unknown record counts as open.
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
    public var before: String?                   // For an update: what the iPhone listed for this app beforehand.

    public init(kind: Kind, device: String, appIdentifier: String, version: String, build: String, packageSHA256: String,
                signedSHA256: String?, signerSHA256: String, profiles: [String: String], budget: ResourceBudget, before: String?) {
        (self.kind, self.device, self.appIdentifier, self.version, self.build) = (kind, device, appIdentifier, version, build)
        (self.packageSHA256, self.signedSHA256, self.signerSHA256, self.profiles) = (packageSHA256, signedSHA256, signerSHA256, profiles)
        (self.budget, self.before) = (budget, before)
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

    mutating func useConsent() throws {
        guard consentDigest == planDigest else { throw OperationError.consentForAnotherPlan }
        guard !consentUsed else { throw OperationError.consentAlreadyUsed }
        consentUsed = true
    }
}

// One file per operation in a private folder (0700), each written whole (0600) and then renamed into place.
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

    public func write(_ record: OperationRecord) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted]
        e.dateEncodingStrategy = .iso8601
        let temp = folder.appendingPathComponent(".\(record.id.uuidString).\(UUID().uuidString).tmp")
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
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
    }

    // Every record; one that can't be read is reported as damaged, and counts as open.
    public func all() -> [Result<OperationRecord, OperationError>] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted().map { name in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  let r = try? d.decode(OperationRecord.self, from: data), r.schema == OperationRecord.schema,
                  r.planDigest == r.plan.digest, name == r.id.uuidString + ".json" else { return .failure(.damagedRecord(name)) }
            return .success(r)
        }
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
        guard journal.open.isEmpty else { throw OperationError.anotherOperationIsOpen }
        let r = OperationRecord(plan: plan)
        try journal.write(r)
        return r
    }

    public func review(_ r: inout OperationRecord) throws { try r.move(to: .reviewed); try journal.write(r) }

    public func authorize(_ r: inout OperationRecord, digest: String) throws { try r.authorize(digest: digest); try journal.write(r) }

    public func withdraw(_ r: inout OperationRecord) throws { try r.move(to: .withdrawn); try journal.write(r) }

    // Stage, record, send once, then look. Returns the state it ends in.
    public func run(_ r: inout OperationRecord) throws -> OperationState {
        guard r.state == .authorized else { throw OperationError.notAllowed(from: r.state, to: .staged) }
        guard journal.open.allSatisfy({ (try? $0.get().id) == r.id }) else { throw OperationError.anotherOperationIsOpen }
        try r.useConsent()
        guard (try? adapter.stageAndVerify(r.plan)) == true else {
            try r.move(to: .withdrawn, note: "staging failed; nothing was sent")
            try journal.write(r)
            return r.state
        }
        try r.move(to: .staged)
        try journal.write(r)
        try r.move(to: .dispatchRecorded)
        try journal.write(r)                   // On disk before the request exists. If this throws, nothing is sent.
        switch adapter.submitOnce(r.plan) {
        case let .refused(why):
            try r.move(to: .refused, note: why)
        case .accepted:
            try r.move(to: .awaitingEvidence, note: "the tool reported acceptance")
        case let .unknown(why):
            try r.move(to: .awaitingEvidence, note: why)
        }
        try journal.write(r)
        if r.state == .awaitingEvidence { return try settle(&r) }
        return r.state
    }

    // Reads the iPhone again. Never sends anything.
    public func settle(_ r: inout OperationRecord) throws -> OperationState {
        guard r.state == .awaitingEvidence || r.state == .unresolved else { throw OperationError.notAllowed(from: r.state, to: .corroborated) }
        switch adapter.reconcile(r.plan) {
        case .matchesPlan: try r.move(to: .corroborated)
        case .unchanged, .different: if r.state != .unresolved { try r.move(to: .unresolved, note: "the iPhone doesn't show the planned app") }
        case .unknown: if r.state == .awaitingEvidence { try r.move(to: .awaitingEvidence, note: "no answer yet") }
        }
        try journal.write(r)
        return r.state
    }
}
