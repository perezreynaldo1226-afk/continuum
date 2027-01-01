import CoreFoundation
import CryptoKit
import Foundation

// For the one-host qualification trial. The hash is over the exact entitlement
// plist bytes reviewed by the owner; it is part of InstallPlan's digest.
public struct SigningPolicy: Codable, Equatable, Sendable {
    public let team: String
    public let applicationIdentifier: String
    public let entitlementsSHA256: String

    public init(team: String, applicationIdentifier: String, entitlementsSHA256: String) {
        self.team = team
        self.applicationIdentifier = applicationIdentifier
        self.entitlementsSHA256 = entitlementsSHA256
    }
}

public enum SigningIdentityProblem: Error, Equatable, Sendable {
    case missingPolicy
    case invalidPolicy
    case unsupportedExecutable
    case missingSignatureEvidence
    case wrongIdentifier
    case wrongTeam
    case wrongCertificate
    case wrongEntitlements
    case incompleteTool
}

// Conservative property-list equality: dictionaries are order-independent,
// arrays order-sensitive, and boolean true is NOT integer 1. A depth limit
// keeps malformed or unreasonable entitlement trees from recursing forever.
enum EntitlementPlist {
    static func read(_ bytes: Data) -> [String: Any]? {
        guard !bytes.isEmpty, bytes.count <= 1024 * 1024,
              let dictionary = (try? PropertyListSerialization.propertyList(from: bytes, format: nil)) as? [String: Any],
              equal(dictionary, dictionary) else { return nil }
        return dictionary
    }

    static func equal(_ a: Any, _ b: Any, depth: Int = 0) -> Bool {
        guard depth <= 32 else { return false }
        if let lhs = a as? [String: Any], let rhs = b as? [String: Any] {
            guard Set(lhs.keys) == Set(rhs.keys) else { return false }
            return lhs.allSatisfy { key, value in
                guard let other = rhs[key] else { return false }
                return equal(value, other, depth: depth + 1)
            }
        }
        if let lhs = a as? [Any], let rhs = b as? [Any] {
            return lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { equal($0.0, $0.1, depth: depth + 1) }
        }
        if let lhs = a as? NSNumber, let rhs = b as? NSNumber {
            let leftBool = CFGetTypeID(lhs) == CFBooleanGetTypeID()
            let rightBool = CFGetTypeID(rhs) == CFBooleanGetTypeID()
            guard leftBool == rightBool else { return false }
            if leftBool { return lhs.boolValue == rhs.boolValue }
            // Refuse cross-type numeric equality, NaN and infinity.
            return String(cString: lhs.objCType) == String(cString: rhs.objCType) &&
                lhs.doubleValue.isFinite && rhs.doubleValue.isFinite && lhs.isEqual(to: rhs)
        }
        if let lhs = a as? String, let rhs = b as? String { return lhs == rhs }
        if let lhs = a as? Data, let rhs = b as? Data { return lhs == rhs }
        if let lhs = a as? Date, let rhs = b as? Date { return lhs == rhs }
        return false
    }
}

enum SigningIdentityMatcher {
    static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func requested(_ bytes: Data, plan: InstallPlan) throws -> [String: Any] {
        guard let policy = plan.signingPolicy else { throw SigningIdentityProblem.missingPolicy }
        guard !policy.team.isEmpty, !plan.appIdentifier.isEmpty,
              policy.team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }),
              policy.applicationIdentifier.hasSuffix("." + plan.appIdentifier),
              policy.applicationIdentifier.count > plan.appIdentifier.count + 1,
              !policy.applicationIdentifier.contains("*"),
              digest(bytes) == policy.entitlementsSHA256,
              let requested = EntitlementPlist.read(bytes),
              requested["application-identifier"] as? String == policy.applicationIdentifier,
              requested["com.apple.developer.team-identifier"] as? String == policy.team
        else { throw SigningIdentityProblem.invalidPolicy }
        return requested
    }

    // The caller has already run the system static verification from the exact
    // staged bundle. These are matching checks, not an independent trust verdict.
    static func matchClaims(_ claims: SignatureClaims, plan: InstallPlan, requested: Data) throws {
        let expected = try self.requested(requested, plan: plan)
        guard claims.kind == .cms, !claims.adhoc, claims.cdhashes.count == 1,
              let xml = claims.entitlements, let actual = EntitlementPlist.read(xml)
        else { throw SigningIdentityProblem.missingSignatureEvidence }
        guard claims.identifier == plan.appIdentifier else { throw SigningIdentityProblem.wrongIdentifier }
        guard claims.teamID == plan.signingPolicy?.team else { throw SigningIdentityProblem.wrongTeam }
        guard EntitlementPlist.equal(expected, actual) else { throw SigningIdentityProblem.wrongEntitlements }
    }

    static func matchSystem(display: Data, entitlements: Data, leafDER: Data,
                            plan: InstallPlan, requested: Data) throws {
        let expected = try self.requested(requested, plan: plan)
        guard !leafDER.isEmpty, digest(leafDER) == plan.signerSHA256 else { throw SigningIdentityProblem.wrongCertificate }
        guard let output = String(data: display, encoding: .utf8) else { throw SigningIdentityProblem.missingSignatureEvidence }
        func one(_ field: String) -> String? {
            let prefix = field + "="
            let entries = output.split(whereSeparator: \.isNewline).filter { $0.hasPrefix(prefix) }
            guard entries.count == 1 else { return nil }
            return String(entries[0].dropFirst(prefix.count))
        }
        guard one("Identifier") == plan.appIdentifier else { throw SigningIdentityProblem.wrongIdentifier }
        guard one("TeamIdentifier") == plan.signingPolicy?.team else { throw SigningIdentityProblem.wrongTeam }
        guard let actual = EntitlementPlist.read(entitlements), EntitlementPlist.equal(expected, actual)
        else { throw SigningIdentityProblem.wrongEntitlements }
    }
}
