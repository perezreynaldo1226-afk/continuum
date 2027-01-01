import Foundation

// Internal transport contract, shared by USB and wireless. No system/device
// implementation is registered. A backend MUST bind every operation to the
// supplied authenticated session, never opportunistically reconnect by name,
// and atomically revalidate the staged digest and any required previous installed
// fingerprint before submitting exactly once.
// These requirements need independent qualification on disposable devices.
protocol BoundDeviceChannel: RouteObservationProviding {
    func upload(_ bytes: Data, on binding: TransportBinding) throws -> StageReceipt
    func readBack(_ receipt: StageReceipt, on binding: TransportBinding, maximum: Int) throws -> Data
    func dispatch(_ receipt: StageReceipt, on binding: TransportBinding, expectedSHA256: String, expectedPreviousFingerprint: String?) -> SubmitResult
    func installed(appIdentifier: String, on binding: TransportBinding) -> InstalledCodeEvidence?
}

struct StageReceipt: Equatable, Sendable {
    let binding: TransportBinding
    let token: String
}

// All these fields must come from independent device readback, NOT the
// uploaded package, expected plan, installer callback or a cached claim.
struct InstalledCodeEvidence: Equatable, Sendable {
    let binding: TransportBinding
    let observedAt: Date
    let identifier: String
    let version: String
    let build: String
    let signerSHA256: String
    let executableSHA256: String
    let profiles: [String: String]
    let independentlyRead: Bool
}

enum BoundTransferProblem: Error, Equatable, Sendable {
    case invalidCandidate, wrongPlan, notReady, alreadyAttempted, wrongReceipt, corruptReadback
}

// A narrow, internal adapter for a single disposable candidate and chosen
// route, with the existing durable coordinator as the sole future caller.
// No production constructor is exposed or connected to the application.
// It validates transfer/reconciliation mechanics, not provisioning authority,
// and cannot be used to conclude that real installation is qualified.
final class BoundTransfer: InstallAdapter, RouteObservationProviding, @unchecked Sendable {
    private let channel: any BoundDeviceChannel
    private let plan: InstallPlan
    private let bytes: Data
    private let signedSHA256: String
    private let executableSHA256: String
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var attemptedStage = false
    private var receipt: StageReceipt?
    private var attemptedDispatch = false

    init(candidate: Data, plan: InstallPlan, channel: any BoundDeviceChannel,
         now: @escaping @Sendable () -> Date = { Date() }) throws {
        guard let digest = plan.signedSHA256, let route = plan.transportBinding,
              route.deviceReference == plan.device, candidate.count <= SigningRehearsal.largest,
              plan.profiles.count == 1, let profileHash = plan.profiles["host"] else {
            throw BoundTransferProblem.invalidCandidate
        }
        let snapshot = candidate.withUnsafeBytes { Data($0) }
        guard SigningIdentityMatcher.digest(snapshot) == digest else { throw BoundTransferProblem.invalidCandidate }
        var limits = ZipLimits()
        limits.entries = 1024
        limits.total = UInt64(SigningRehearsal.largest)
        limits.read = SigningRehearsal.largest
        let evidence = try PackageInspection.inspect(data: snapshot, limits: limits)
        guard evidence.extensions.isEmpty, evidence.frameworks == 0,
              evidence.app.identifier == plan.appIdentifier, evidence.app.version == plan.version,
              evidence.app.build == plan.build else { throw BoundTransferProblem.invalidCandidate }
        let zip = try ZipArchive(data: snapshot, limits: limits)
        let root = "Payload/\(evidence.appName)/"
        guard let program = zip.entries.first(where: { $0.name == root + evidence.app.executable && !$0.isDirectory }),
              let profile = zip.entries.first(where: { $0.name == root + "embedded.mobileprovision" && !$0.isDirectory }),
              SigningIdentityMatcher.digest(try zip.read(profile)) == profileHash else {
            throw BoundTransferProblem.invalidCandidate
        }
        self.plan = plan
        self.channel = channel
        self.bytes = snapshot
        self.signedSHA256 = digest
        self.executableSHA256 = SigningIdentityMatcher.digest(try zip.read(program))
        self.now = now
    }

    func matchesExecutable(_ digest: String) -> Bool { executableSHA256 == digest }

    func observeRoute(for plan: InstallPlan) -> RouteObservation? {
        guard plan == self.plan else { return nil }
        return channel.observeRoute(for: plan)
    }

    private func ready(_ requested: InstallPlan) throws -> TransportBinding {
        guard requested == plan else { throw BoundTransferProblem.wrongPlan }
        guard let route = plan.transportBinding, let observed = observeRoute(for: plan),
              TransportGate.evaluate(plan: plan, observation: observed, now: now()) == .readyForReview else {
            throw BoundTransferProblem.notReady
        }
        return route
    }

    private func verify(_ receipt: StageReceipt, on binding: TransportBinding) throws {
        guard receipt.binding == binding, !receipt.token.isEmpty else { throw BoundTransferProblem.wrongReceipt }
        let read = try channel.readBack(receipt, on: binding, maximum: bytes.count)
        guard read.count == bytes.count, SigningIdentityMatcher.digest(read) == signedSHA256,
              read == bytes else { throw BoundTransferProblem.corruptReadback }
    }

    func stageAndVerify(_ requested: InstallPlan) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        let binding = try ready(requested)
        guard !attemptedStage else { throw BoundTransferProblem.alreadyAttempted }
        attemptedStage = true
        let staged = try channel.upload(bytes, on: binding)
        _ = try ready(requested)
        try verify(staged, on: binding)
        _ = try ready(requested)
        receipt = staged
        return true
    }

    func submitOnce(_ requested: InstallPlan) -> SubmitResult {
        submitOnce(requested, preflight: {})
    }

    func submitOnce(_ requested: InstallPlan, preflight: () throws -> Void) -> SubmitResult {
        lock.lock(); defer { lock.unlock() }
        guard requested == plan, !attemptedDispatch else {
            return .unknown("dispatch not repeated")
        }
        attemptedDispatch = true
        guard let receipt else { return .refused("no verified staged candidate; nothing sent") }
        do {
            let binding = try ready(requested)
            // A readback at upload time is insufficient: check again at
            // dispatch. Backend must reject any substitution in the final gap.
            try verify(receipt, on: binding)
            _ = try ready(requested)
            try preflight()
            _ = try ready(requested)
            return channel.dispatch(receipt, on: binding, expectedSHA256: signedSHA256,
                                    expectedPreviousFingerprint: plan.refreshBinding?.previousFingerprint)
        } catch {
            return .refused("selected route or staged bytes changed; nothing sent")
        }
    }

    func reconcile(_ requested: InstallPlan) -> Reconciliation {
        lock.lock(); defer { lock.unlock() }
        guard let binding = try? ready(requested),
              let report = channel.installed(appIdentifier: plan.appIdentifier, on: binding),
              report.binding == binding, report.independentlyRead,
              report.identifier == plan.appIdentifier else { return .unknown }
        let age = now().timeIntervalSince(report.observedAt)
        guard age.isFinite, age >= 0, age <= TransportGate.observationLifetime,
              (try? ready(requested)) == binding else { return .unknown }
        // Missing identity is not a negative or positive verdict. Full role
        // hashes and the installed executable must be independently observed.
        let hashes = [report.signerSHA256, report.executableSHA256] + Array(report.profiles.values)
        guard !report.version.isEmpty, !report.build.isEmpty,
              Set(report.profiles.keys) == Set(plan.profiles.keys),
              hashes.allSatisfy({ $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } })
        else { return .unknown }
        guard report.version == plan.version, report.build == plan.build,
              report.signerSHA256 == plan.signerSHA256, report.executableSHA256 == executableSHA256,
              report.profiles == plan.profiles else { return .different }
        return .matchesPlan
    }
}
