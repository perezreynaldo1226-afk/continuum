import ContinuumCore
import Foundation

/// Existing Sentinel behavior stays the default. The narrow Continuum policy
/// is for a single root app (+ frameworks only), not generic wildcard expansion.
public enum SigningEntitlementPolicy: Sendable {
    case profileDefaults
    case continuumHostedRoot

    public func validate(parts: [PlannedPart]) throws {
        if case .continuumHostedRoot = self {
            guard parts.count == 1, let root = parts.first, root.path.isEmpty,
                  root.originalIdentifier == "org.continuum.next" else {
                throw EngineError(.signing, .profile, "The Continuum entitlement policy is for the single Continuum root only.")
            }
        }
    }

    public static func continuumGroups(team: String) throws -> [String] {
        guard team.utf8.count == 10, team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else {
            throw EngineError(.signing, .profile, "Invalid team for Continuum's keychain groups.")
        }
        let own = team + ".org.continuum.next"
        return [own] + (1...16).map { own + ".hosted." + String($0) }
    }

    public func entitlements(profile: Profile, part: PlannedPart) throws -> [String: PlistValue] {
        switch self {
        case .profileDefaults:
            return try profile.entitlements(for: part.installedIdentifier)
        case .continuumHostedRoot:
            try validate(parts: [part])
            let team = profile.metadata.team
            let required = try Self.continuumGroups(team: team)
            guard part.installedIdentifier == "org.continuum.next." + team,
                  profile.covers(part.installedIdentifier),
                  profile.entitlements["application-identifier"] == .string(team + "." + part.installedIdentifier),
                  profile.entitlements["com.apple.developer.team-identifier"] == .string(team),
                  profile.entitlements["get-task-allow"] == .bool(true),
                  case .array(let values)? = profile.entitlements["keychain-access-groups"] else {
                throw EngineError(.signing, .profile, "The development profile does not match Continuum's explicit identity.")
            }
            let grants = values.compactMap { value -> String? in if case .string(let text) = value { return text }; return nil }
            guard grants.count == values.count, Set(grants).count == grants.count,
                  grants.allSatisfy({ $0.hasPrefix(team + ".") && ($0 == team + ".*" || !$0.contains("*")) }),
                  required.allSatisfy({ grants.contains($0) || grants.contains(team + ".*") }) else {
                throw EngineError(.signing, .profile, "The profile does not authorize every exact Continuum keychain group.")
            }
            // Emit just the known app entitlement template and the exact
            // development identity. Other granted capabilities are not copied.
            return ["application-identifier": .string(team + "." + part.installedIdentifier),
                    "com.apple.developer.team-identifier": .string(team),
                    "get-task-allow": .bool(true),
                    "keychain-access-groups": .array(required.map { .string($0) })]
        }
    }
}
