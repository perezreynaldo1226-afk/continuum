import Foundation

// Part of the exact owner-reviewed plan digest; no credential, device address
// or file path. Fingerprints bind independently read old/new installed code,
// role profiles and expiry. A backup and a test data sentinel are separate.
public struct RefreshBinding: Codable, Equatable, Sendable {
    public let previousFingerprint: String
    public let replacementFingerprint: String
    public let backupSHA256: String
    public let sentinelSHA256: String
}

// Internal, disposable-fixture qualification boundary. A future device
// implementation must obtain code and profile evidence independently and
// prove backup readback and data preservation rather than supply guesses.
struct RefreshFacts: Equatable, Sendable {
    let state: RefreshState
    let profileSHA256: [String: String]
    let executableSHA256: String
    let sentinelSHA256: String?

    var fingerprint: String? {
        guard state.effectiveExpiry != nil, Set(profileSHA256.keys) == state.roles,
              validHash(executableSHA256), profileSHA256.values.allSatisfy(validHash) else { return nil }
        struct Stable: Encodable {
            let identity: RefreshIdentity
            let profiles: [String: String]
            let executable: String
            let expiry: [String: Date]
            let certificateExpiry: Date
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let bytes = try? encoder.encode(Stable(identity: state.identity, profiles: profileSHA256,
                    executable: executableSHA256, expiry: state.profilesExpire, certificateExpiry: state.certificateExpires))
        else { return nil }
        return SigningIdentityMatcher.digest(bytes)
    }
}

private func validHash(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

struct RefreshBackupEvidence: Equatable, Sendable {
    let previousFingerprint: String
    let backupSHA256: String
    let sentinelSHA256: String
    let verifiedReadback: Bool
}

struct RefreshReviewEvidence: Equatable, Sendable {
    let installed: RefreshFacts
    let candidate: RefreshFacts
    let backup: RefreshBackupEvidence
}

enum RefreshExecutionProblem: Error, Equatable, Sendable {
    case invalidPlan, notDue, blocked(RefreshBlocker), incompleteEvidence, changedEvidence
}

enum RefreshExecutionGate {
    // Review, never dispatch. Callers must present a signed candidate from a
    // separate approved signing/provisioning operation. This is not that step.
    static func prepare(draft: InstallPlan, evidence: RefreshReviewEvidence,
                        observation: RouteObservation, now: Date) throws -> InstallPlan {
        guard draft.refreshBinding == nil, draft.kind == .update, let route = draft.transportBinding,
              let signed = draft.signedSHA256, validHash(signed), let policy = draft.signingPolicy,
              draft.budget == ResourceBudget() else { throw RefreshExecutionProblem.invalidPlan }
        let identity = evidence.installed.state.identity
        guard identity.device == draft.device, identity.appIdentifier == draft.appIdentifier,
              identity.version == draft.version, identity.build == draft.build,
              identity.signerSHA256 == draft.signerSHA256, identity.unsignedArtifactSHA256 == draft.packageSHA256,
              identity.entitlementPolicySHA256 == policy.entitlementsSHA256,
              evidence.candidate.profileSHA256 == draft.profiles else { throw RefreshExecutionProblem.invalidPlan }
        let binding = try evaluate(evidence, route: route, observation: observation, now: now)
        guard draft.before == nil || draft.before == binding.previousFingerprint else {
            throw RefreshExecutionProblem.changedEvidence
        }
        var reviewed = draft
        reviewed.before = binding.previousFingerprint
        reviewed.refreshBinding = binding
        return reviewed
    }

    static func evaluate(_ evidence: RefreshReviewEvidence, route: TransportBinding,
                         observation: RouteObservation, now: Date) throws -> RefreshBinding {
        guard let previous = evidence.installed.fingerprint, let replacement = evidence.candidate.fingerprint,
              previous != replacement, let sentinel = evidence.installed.sentinelSHA256, validHash(sentinel)
        else { throw RefreshExecutionProblem.incompleteEvidence }
        let backup = evidence.backup
        let backupOK = backup.verifiedReadback && backup.previousFingerprint == previous &&
            validHash(backup.backupSHA256) && backup.sentinelSHA256 == sentinel
        // Renew every role's profile; an unchanged profile cannot demonstrate
        // increased expiry. This deliberately limits the first trial.
        guard evidence.installed.profileSHA256.allSatisfy({ role, old in
            evidence.candidate.profileSHA256[role].map { $0 != old } == true
        }) else { throw RefreshExecutionProblem.incompleteEvidence }
        switch RefreshPlanner.review(installed: evidence.installed.state, candidate: evidence.candidate.state,
                                     choice: route, observation: observation, backupCorroborated: backupOK, now: now) {
        case .notDue: throw RefreshExecutionProblem.notDue
        case let .blocked(reason): throw RefreshExecutionProblem.blocked(reason)
        case .reviewRequired:
            return RefreshBinding(previousFingerprint: previous, replacementFingerprint: replacement,
                                  backupSHA256: backup.backupSHA256, sentinelSHA256: sentinel)
        }
    }

    static func revalidate(plan: InstallPlan, evidence: RefreshReviewEvidence,
                           observation: RouteObservation, now: Date) throws {
        guard let bound = plan.refreshBinding, plan.before == bound.previousFingerprint else {
            throw RefreshExecutionProblem.invalidPlan
        }
        var draft = plan
        draft.refreshBinding = nil
        draft.before = nil
        guard try prepare(draft: draft, evidence: evidence, observation: observation, now: now) == plan else {
            throw RefreshExecutionProblem.changedEvidence
        }
    }
}

protocol RefreshEvidenceProviding: Sendable {
    func beforeRefresh(_ plan: InstallPlan) -> RefreshReviewEvidence?
    // Device-sourced post-install evidence, not the candidate metadata.
    func afterRefresh(_ plan: InstallPlan) -> RefreshFacts?
}

protocol RefreshPreflightProviding: Sendable {
    func refreshPreflight(_ plan: InstallPlan) throws
}

// Fixture-only adapter composed with the shared transport implementation.
// The journal still owns dispatch permission and crash recovery. Production
// qualification requires a real readback provider and actual app-data test.
final class RefreshExecutionAdapter: InstallAdapter, RouteObservationProviding, RefreshPreflightProviding, Sendable {
    private let transfer: BoundTransfer
    private let evidence: any RefreshEvidenceProviding
    private let plan: InstallPlan
    private let now: @Sendable () -> Date

    init(candidate: Data, plan: InstallPlan, channel: any BoundDeviceChannel,
         evidence: any RefreshEvidenceProviding, now: @escaping @Sendable () -> Date = { Date() }) throws {
        guard plan.refreshBinding != nil else { throw RefreshExecutionProblem.invalidPlan }
        self.plan = plan
        self.transfer = try BoundTransfer(candidate: candidate, plan: plan, channel: channel, now: now)
        self.evidence = evidence
        self.now = now
    }

    func observeRoute(for plan: InstallPlan) -> RouteObservation? { transfer.observeRoute(for: plan) }

    func refreshPreflight(_ requested: InstallPlan) throws {
        guard requested == plan, let current = evidence.beforeRefresh(plan),
              let route = observeRoute(for: plan),
              transfer.matchesExecutable(current.candidate.executableSHA256) else {
            throw RefreshExecutionProblem.incompleteEvidence
        }
        try RefreshExecutionGate.revalidate(plan: plan, evidence: current, observation: route, now: now())
    }

    func stageAndVerify(_ requested: InstallPlan) throws -> Bool {
        try refreshPreflight(requested)
        return try transfer.stageAndVerify(requested)
    }

    func submitOnce(_ requested: InstallPlan) -> SubmitResult {
        transfer.submitOnce(requested, preflight: { try refreshPreflight(requested) })
    }

    func reconcile(_ requested: InstallPlan) -> Reconciliation {
        guard requested == plan, let bound = plan.refreshBinding else { return .unknown }
        let code = transfer.reconcile(requested)
        guard code == .matchesPlan else { return code }
        guard let after = evidence.afterRefresh(plan), let fingerprint = after.fingerprint,
              !after.state.unresolvedOperation else { return .unknown }
        let age = now().timeIntervalSince(after.state.observedAt)
        guard age.isFinite, age >= 0, age <= RefreshPlanner.inventoryLifetime,
              let sentinel = after.sentinelSHA256, validHash(sentinel),
              let observed = observeRoute(for: plan),
              TransportGate.evaluate(plan: plan, observation: observed, now: now()) == .readyForReview
        else { return .unknown }
        guard fingerprint == bound.replacementFingerprint, sentinel == bound.sentinelSHA256 else { return .different }
        return .matchesPlan
    }
}
