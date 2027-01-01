import Foundation
import Security

public enum DeviceTrialReportProblem: Error, Equatable, Sendable {
    case randomUnavailable, wrongPlan, invalidReport, wrongChallenge, wrongIdentity, wrongCode, wrongProfile, dataChanged
}

// This confirms byte correspondence for our controlled reporting fixture,
// only when its two files were read from the authorized installed app. It
// does not authenticate their origin, identify a device, authorize an
// installation, or generalize to an arbitrary/untrusted third-party app.
public struct DeviceTrialResult: Equatable, Sendable {
    public let executableSHA256: String
    public let profileSHA256: String
    public let sentinelSHA256: String
    public let previousSentinelMatched: Bool?
    public let controlledFixtureOnly = true
    public let installEligible = false
}

public enum DeviceTrialReportCheck {
    public static let identifier = "org.continuum.fixture.device-trial"

    public static func challenge() throws -> String {
        var bytes = Data(count: 32)
        let count = bytes.count
        let status = bytes.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        guard status == errSecSuccess else { throw DeviceTrialReportProblem.randomUnavailable }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    // The original expected package is already separately verified under the
    // final plan. The caller must use a NEW challenge each read, and acquire
    // the report and executable through the explicitly chosen device session
    // or owner export. Never accept either file from the candidate directory.
    public static func check(report: Data, readBackExecutable: Data, expectedCandidate: Data, plan: InstallPlan,
                             challenge: String, previousSentinel: String?) throws -> DeviceTrialResult {
        guard valid(challenge), plan.appIdentifier == identifier, plan.profiles.count == 1,
              let signed = plan.signedSHA256, valid(signed),
              expectedCandidate.count <= SigningRehearsal.largest,
              SigningIdentityMatcher.digest(expectedCandidate) == signed,
              previousSentinel.map(valid) ?? true else { throw DeviceTrialReportProblem.wrongPlan }
        guard report.count <= 16 * 1024, readBackExecutable.count <= SigningRehearsal.largest,
              let fields = (try? JSONSerialization.jsonObject(with: report)) as? [String: Any],
              Set(fields.keys) == ["schema", "challenge", "identifier", "version", "build", "executableSHA256", "profileSHA256", "sentinelSHA256"],
              let value = try? JSONDecoder().decode(Wire.self, from: report), value.schema == 1,
              valid(value.executableSHA256), valid(value.profileSHA256), valid(value.sentinelSHA256)
        else { throw DeviceTrialReportProblem.invalidReport }
        guard value.challenge == challenge else { throw DeviceTrialReportProblem.wrongChallenge }
        guard value.identifier == plan.appIdentifier, value.version == plan.version, value.build == plan.build else {
            throw DeviceTrialReportProblem.wrongIdentity
        }

        let bytes = expectedCandidate.withUnsafeBytes { Data($0) }
        guard SigningIdentityMatcher.digest(bytes) == signed else { throw DeviceTrialReportProblem.wrongPlan }
        var limits = ZipLimits()
        limits.entries = 1024
        limits.total = UInt64(SigningRehearsal.largest)
        limits.read = SigningRehearsal.largest
        let evidence = try PackageInspection.inspect(data: bytes, limits: limits)
        guard evidence.app.identifier == plan.appIdentifier, evidence.app.version == plan.version,
              evidence.app.build == plan.build, evidence.extensions.isEmpty, evidence.frameworks == 0 else {
            throw DeviceTrialReportProblem.wrongPlan
        }
        let archive = try ZipArchive(data: bytes, limits: limits)
        let root = "Payload/\(evidence.appName)/"
        guard let program = archive.entries.first(where: { $0.name == root + evidence.app.executable && !$0.isDirectory }),
              let profile = archive.entries.first(where: { $0.name == root + "embedded.mobileprovision" && !$0.isDirectory })
        else { throw DeviceTrialReportProblem.wrongPlan }
        let expectedProgram = try archive.read(program), expectedProfile = try archive.read(profile)
        let codeHash = SigningIdentityMatcher.digest(expectedProgram), profileHash = SigningIdentityMatcher.digest(expectedProfile)
        guard plan.profiles["host"] == profileHash, value.profileSHA256 == profileHash else {
            throw DeviceTrialReportProblem.wrongProfile
        }
        guard readBackExecutable == expectedProgram, value.executableSHA256 == codeHash,
              SigningIdentityMatcher.digest(readBackExecutable) == codeHash else { throw DeviceTrialReportProblem.wrongCode }
        if let previousSentinel, previousSentinel != value.sentinelSHA256 { throw DeviceTrialReportProblem.dataChanged }
        return DeviceTrialResult(executableSHA256: codeHash, profileSHA256: profileHash, sentinelSHA256: value.sentinelSHA256,
                                 previousSentinelMatched: previousSentinel.map { $0 == value.sentinelSHA256 })
    }

    private struct Wire: Decodable {
        let schema: Int
        let challenge: String
        let identifier: String
        let version: String
        let build: String
        let executableSHA256: String
        let profileSHA256: String
        let sentinelSHA256: String
    }

    private static func valid(_ string: String) -> Bool {
        string.utf8.count == 64 && string.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
