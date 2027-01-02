import Foundation

/// Bootstrap and replacement versions for the one-time identity-import trial.
/// Keep distinct version/build numbers for each distinct signed fixture.
public enum LocalFixtureTrial {
    public static let originalIdentifier = "org.continuum.next.sentinel"
    public static let bootstrapVersion = "1.2"
    public static let bootstrapBuild = "3"
    public static let updateVersion = "1.3"
    public static let updateBuild = "4"
}

/// The initial local self-update test is deliberately restricted to Sentinel.
/// Directory fingerprints use LocalBundleFingerprint.scheme, not raw IPA bytes.
/// The signer supplies the plan, original IPA digest, exact staged bundle digest,
/// the signed executable/profile hashes, and existing identity reference.
public struct LocalFixtureCandidate: Sendable {
    public let plan: InstallPlan
    public let app: URL
    public let executableSHA256: String
    public let profileSHA256: String

    public init(plan: InstallPlan, app: URL, executableSHA256: String, profileSHA256: String) {
        self.plan = plan
        self.app = app
        self.executableSHA256 = executableSHA256
        self.profileSHA256 = profileSHA256
    }
}

/// A separate adapter must verify the actual signed bundle, signature, profile,
/// device membership and identity before returning. It verifies Sentinel LocalFixtureTrial.updateVersion/updateBuild
/// and exact candidate hashes; a mock is NOT real proof.
public protocol LocalFixtureSignatureVerifier: Sendable {
    func verify(_ candidate: LocalFixtureCandidate) async throws
}
