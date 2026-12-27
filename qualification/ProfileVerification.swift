import Foundation

// Decision-only contract. A trusted device adapter must establish provenance,
// authenticate and parse profiles, and bind them to installed components.
// Never accept records from a guest, a cache, or a journal as trusted evidence.
public enum ProfileVerification {
    public struct Component: Equatable, Sendable {
        public let installedID: String
        public let applicationIdentifier: String
        public let teamID: String
        public let signingCertificateSHA256: String
        public let entitlementSHA256: String
        public let previousProfile: UUID
        public let previousEffectiveExpiry: Date
        public let expectedProfile: UUID
        public let expectedExpiry: Date
    }
    public struct Plan: Sendable {
        public let attemptID: UUID
        public let deviceID: String
        public let dispatchedAt: Date
        public let components: [Component]
    }
    public enum Source: Sendable { case profileInventory, installedBinding }
    public struct Observation: Sendable {
        public let attemptID: UUID
        public let deviceID: String
        public let observedAt: Date
        public let source: Source
        public let installedID: String
        public let applicationIdentifier: String
        public let teamID: String
        public let signingCertificateSHA256: String
        public let entitlementSHA256: String
        public let profileID: UUID
        public let expiry: Date
    }
    public enum Decision: Equatable, Sendable {
        case invalidPlan
        case incompleteOrMismatched
        case profilePresenceOnly
        // Still not an OS launch guarantee, or authority to update a database.
        // Caller must prove the adapter's identity, isolation and trust first.
        case bindingEvidenceMatches(effectiveExpiry: Date)
    }

    static func hashShape(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    public static func evaluate(_ plan: Plan, observations: [Observation], now: Date) -> Decision {
        let ids = Set(plan.components.map(\.installedID))
        guard !plan.deviceID.isEmpty, !ids.isEmpty, ids.count == plan.components.count,
              plan.dispatchedAt <= now,
              plan.components.allSatisfy({
                  !$0.installedID.isEmpty && !$0.applicationIdentifier.isEmpty &&
                  !$0.teamID.isEmpty && hashShape($0.signingCertificateSHA256) &&
                  hashShape($0.entitlementSHA256) &&
                  $0.previousProfile != $0.expectedProfile &&
                  $0.expectedExpiry > max(now, $0.previousEffectiveExpiry)
              }) else { return .invalidPlan }
        // Reject duplicate, partial, ambiguous or excess evidence rather than
        // guessing which candidate was selected for the installed component.
        let observedIDs = Set(observations.map(\.installedID))
        guard observations.count == plan.components.count, observedIDs == ids else {
            return .incompleteOrMismatched
        }
        var hasInventoryOnly = false
        var earliest: Date?
        for component in plan.components {
            guard let o = observations.first(where: { $0.installedID == component.installedID }),
                  o.attemptID == plan.attemptID, o.deviceID == plan.deviceID,
                  o.observedAt >= plan.dispatchedAt, o.observedAt <= now,
                  now.timeIntervalSince(o.observedAt) <= 300,
                  o.applicationIdentifier == component.applicationIdentifier,
                  o.teamID == component.teamID,
                  o.signingCertificateSHA256 == component.signingCertificateSHA256,
                  o.entitlementSHA256 == component.entitlementSHA256,
                  o.profileID == component.expectedProfile,
                  o.expiry == component.expectedExpiry,
                  o.expiry > max(now, component.previousEffectiveExpiry) else {
                return .incompleteOrMismatched
            }
            if case .profileInventory = o.source { hasInventoryOnly = true }
            earliest = earliest.map { min($0, o.expiry) } ?? o.expiry
        }
        if hasInventoryOnly { return .profilePresenceOnly }
        guard let expiry = earliest else { return .incompleteOrMismatched }
        return .bindingEvidenceMatches(effectiveExpiry: expiry)
    }
}
