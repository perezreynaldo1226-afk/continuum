import Foundation

// Refresh is NOT an ordinary version upgrade: the same installed app/version,
// signing certificate and storage/permission identity must be preserved. These
// observations will be populated by qualified adapters, not by a UI checkbox.
public struct RefreshIdentity: Codable, Equatable, Sendable {
    public let device: String
    public let appIdentifier: String
    public let version: String
    public let build: String
    public let signerSHA256: String
    public let entitlementPolicySHA256: String
    public let unsignedArtifactSHA256: String

    public init(device: String, appIdentifier: String, version: String, build: String, signerSHA256: String,
                entitlementPolicySHA256: String, unsignedArtifactSHA256: String) {
        self.device = device
        self.appIdentifier = appIdentifier
        self.version = version
        self.build = build
        self.signerSHA256 = signerSHA256
        self.entitlementPolicySHA256 = entitlementPolicySHA256
        self.unsignedArtifactSHA256 = unsignedArtifactSHA256
    }

    var complete: Bool {
        func digest(_ s: String) -> Bool {
            s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        return !device.isEmpty && !appIdentifier.isEmpty && !version.isEmpty && !build.isEmpty &&
            digest(signerSHA256) && digest(entitlementPolicySHA256) && digest(unsignedArtifactSHA256)
    }
}

public struct RefreshState: Equatable, Sendable {
    public let identity: RefreshIdentity
    public let roles: Set<String>
    public let profilesExpire: [String: Date]
    public let certificateExpires: Date
    public let observedAt: Date
    public let inventoryComplete: Bool
    public let unresolvedOperation: Bool

    public init(identity: RefreshIdentity, roles: Set<String>, profilesExpire: [String: Date], certificateExpires: Date,
                observedAt: Date, inventoryComplete: Bool, unresolvedOperation: Bool) {
        self.identity = identity
        self.roles = roles
        self.profilesExpire = profilesExpire
        self.certificateExpires = certificateExpires
        self.observedAt = observedAt
        self.inventoryComplete = inventoryComplete
        self.unresolvedOperation = unresolvedOperation
    }

    var effectiveExpiry: Date? {
        guard inventoryComplete, identity.complete, !roles.isEmpty, roles.contains("host"),
              roles == Set(profilesExpire.keys), let first = profilesExpire.values.min(),
              certificateExpires.timeIntervalSince1970.isFinite,
              profilesExpire.values.allSatisfy({ $0.timeIntervalSince1970.isFinite }) else { return nil }
        return min(first, certificateExpires)
    }
}

public enum RefreshBlocker: String, Equatable, Sendable {
    case incompleteInventory, staleInventory, unresolvedPreviousOperation, alreadyExpired, changedIdentity,
         incompleteCandidate, insufficientExtension, routeNotReady, missingBackup
}

public enum RefreshUrgency: String, Equatable, Sendable { case due, urgent }
public enum RefreshDecision: Equatable, Sendable {
    case notDue(checkAt: Date)
    case reviewRequired(RefreshUrgency, expires: Date)
    case blocked(RefreshBlocker)
}

// Policy only: the scheduler can request review, never dispatch a mutation.
// Background wake/sleep, transport pairing and retry policy remain separate.
public enum RefreshPlanner {
    public static let dueWindow: TimeInterval = 48 * 3600
    public static let urgentWindow: TimeInterval = 24 * 3600
    public static let minimumExtension: TimeInterval = 24 * 3600
    public static let inventoryLifetime: TimeInterval = 60

    public static func evaluate(_ state: RefreshState, now: Date) -> RefreshDecision {
        guard !state.unresolvedOperation else { return .blocked(.unresolvedPreviousOperation) }
        guard let expiry = state.effectiveExpiry else { return .blocked(.incompleteInventory) }
        let age = now.timeIntervalSince(state.observedAt)
        guard age.isFinite, age >= 0, age <= inventoryLifetime else { return .blocked(.staleInventory) }
        let remaining = expiry.timeIntervalSince(now)
        guard remaining > 0 else { return .blocked(.alreadyExpired) }
        if remaining > dueWindow { return .notDue(checkAt: expiry.addingTimeInterval(-dueWindow)) }
        return .reviewRequired(remaining <= urgentWindow ? .urgent : .due, expires: expiry)
    }

    // A proposed refresh must extend the earliest expiry, preserve every role
    // and exact installed identity, and have a presently qualified chosen route.
    // Backup evidence is an explicit prerequisite; it is not a full-data promise.
    // Passing still means review required, never automatic dispatch.
    public static func review(installed: RefreshState, candidate: RefreshState, choice: TransportBinding,
                              observation: RouteObservation, backupCorroborated: Bool, now: Date) -> RefreshDecision {
        let decision = evaluate(installed, now: now)
        guard case let .reviewRequired(urgency, expiry) = decision else { return decision }
        guard !candidate.unresolvedOperation else { return .blocked(.unresolvedPreviousOperation) }
        guard installed.identity == candidate.identity, installed.roles == candidate.roles,
              installed.certificateExpires == candidate.certificateExpires
        else { return .blocked(.changedIdentity) }
        guard let newExpiry = candidate.effectiveExpiry else { return .blocked(.incompleteCandidate) }
        let age = now.timeIntervalSince(candidate.observedAt)
        guard age.isFinite, age >= 0, age <= inventoryLifetime else { return .blocked(.staleInventory) }
        guard newExpiry.timeIntervalSince(expiry) >= minimumExtension,
              installed.profilesExpire.allSatisfy({ role, old in
                  candidate.profilesExpire[role].map { $0 >= old } == true
              }) else { return .blocked(.insufficientExtension) }
        guard backupCorroborated else { return .blocked(.missingBackup) }
        guard TransportGate.evaluate(device: installed.identity.device, choice: choice, observation: observation, now: now) == .readyForReview
        else { return .blocked(.routeNotReady) }
        return .reviewRequired(urgency, expires: expiry)
    }
}
