import CryptoKit
import Foundation

// The decoded contents of a provisioning profile are claims, not a trust decision.
// A later verifier must authenticate the CMS, validate the certificate chain and compare the
// final signed bundle. Neither this type nor its matching result authorizes signing/install.
public enum ProfileProblem: Error, Equatable, Sendable {
    case malformedPayload
    case decodeFailed
    case unsuitable
}

public enum ProfileMismatch: String, Equatable, Sendable {
    case team, appIdentifier, device, certificate, validity, entitlements
}

public struct ProfileExpectation: Sendable {
    public let team: String
    public let applicationIdentifier: String // Full application-identifier, including prefix.
    public let device: String
    public let certificateSHA256: String
    public let requestedEntitlements: Data   // Exact planned entitlement plist, not inferred from profile.

    public init(team: String, applicationIdentifier: String, device: String, certificateSHA256: String, requestedEntitlements: Data) {
        self.team = team
        self.applicationIdentifier = applicationIdentifier
        self.device = device
        self.certificateSHA256 = certificateSHA256
        self.requestedEntitlements = requestedEntitlements
    }
}

public struct ProfileClaims: Sendable {
    private let teams: [String]
    private let devices: [String]
    private let certificates: [String]
    private let creation: Date
    public let expiration: Date
    private let entitlements: Data

    public static func readDecodedPayload(_ data: Data) throws -> ProfileClaims {
        guard data.count <= 4 * 1024 * 1024,
              let root = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let teams = root["TeamIdentifier"] as? [String], !teams.isEmpty,
              let devices = root["ProvisionedDevices"] as? [String], !devices.isEmpty,
              let certificates = root["DeveloperCertificates"] as? [Data], !certificates.isEmpty,
              certificates.allSatisfy({ !$0.isEmpty }),
              let creation = root["CreationDate"] as? Date, let expiry = root["ExpirationDate"] as? Date,
              creation < expiry,
              let entitlements = root["Entitlements"] as? [String: Any],
              let app = entitlements["application-identifier"] as? String, !app.isEmpty,
              let team = entitlements["com.apple.developer.team-identifier"] as? String, teams.contains(team),
              let plist = try? PropertyListSerialization.data(fromPropertyList: entitlements, format: .binary, options: 0)
        else { throw ProfileProblem.malformedPayload }
        // Only explicitly listed devices are supported in this development path; no enterprise/all-device assumption.
        if let all = root["ProvisionsAllDevices"], (all as? Bool) != false { throw ProfileProblem.unsuitable }
        return ProfileClaims(teams: teams, devices: devices,
                             certificates: certificates.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() },
                             creation: creation, expiration: expiry, entitlements: plist)
    }

    // Conservative exact-identifier admission for the current Continuum workflow. Wildcards are not expanded.
    // Group arrays are compared as sets of literal entries. Other entitlement values must match exactly.
    // This may refuse a legitimate profile; it must never silently relax or strip requested permissions.
    public func mismatches(for expected: ProfileExpectation, now: Date, minimumValidity: TimeInterval = 0) -> [ProfileMismatch] {
        guard let granted = (try? PropertyListSerialization.propertyList(from: entitlements, format: nil)) as? [String: Any],
              let asked = (try? PropertyListSerialization.propertyList(from: expected.requestedEntitlements, format: nil)) as? [String: Any]
        else { return [.entitlements] }
        var result: [ProfileMismatch] = []
        if expected.team.isEmpty || !teams.contains(expected.team) || granted["com.apple.developer.team-identifier"] as? String != expected.team {
            result.append(.team)
        }
        if expected.applicationIdentifier.isEmpty || expected.applicationIdentifier.contains("*") ||
            granted["application-identifier"] as? String != expected.applicationIdentifier {
            result.append(.appIdentifier)
        }
        if expected.device.isEmpty || !devices.contains(expected.device) { result.append(.device) }
        if !certificates.contains(expected.certificateSHA256.lowercased()) { result.append(.certificate) }
        if !minimumValidity.isFinite || minimumValidity < 0 || creation > now || expiration <= now.addingTimeInterval(minimumValidity) {
            result.append(.validity)
        }
        let groups: Set<String> = ["com.apple.security.application-groups", "keychain-access-groups"]
        let identityMatches = asked["application-identifier"] as? String == expected.applicationIdentifier &&
            asked["com.apple.developer.team-identifier"] as? String == expected.team
        let permissionsMatch = asked.allSatisfy { key, value in
            guard let allowed = granted[key] else { return false }
            if groups.contains(key) {
                guard let request = value as? [String], let grant = allowed as? [String],
                      request.allSatisfy({ !$0.isEmpty && !$0.contains("*") }) else { return false }
                return Set(request).isSubset(of: Set(grant))
            }
            // NSDictionary's plist comparison avoids comparing descriptions of heterogeneous values.
            return NSDictionary(dictionary: ["value": value]).isEqual(to: ["value": allowed])
        }
        if !identityMatches || !permissionsMatch { result.append(.entitlements) }
        return result
    }
}

// The proven system CMS decoder is the proposed read-only adapter; no process runs unless a caller
// supplies a runner. No UI or live signing path invokes it. A successful decode is NOT CMS trust.
public enum ProfileDecoder {
    public static func command(for stagedProfile: URL) -> BoundedProcess {
        BoundedProcess(executable: URL(fileURLWithPath: "/usr/bin/security"),
                       arguments: ["cms", "-D", "-i", stagedProfile.path], timeout: 15, limit: 4 * 1024 * 1024)
    }

    public static func claims(for stagedProfile: URL, using runner: (BoundedProcess) -> ProcessOutcome) throws -> ProfileClaims {
        guard case let .exited(status, stdout, _, truncated) = runner(command(for: stagedProfile)),
              status == 0, !truncated else { throw ProfileProblem.decodeFailed }
        return try ProfileClaims.readDecodedPayload(stdout)
    }
}
