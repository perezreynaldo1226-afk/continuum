// The engines' interfaces, small enough to mock. Each engine owns its side; the hosts and the other engines see only
// these. Container and Signing: Claude. Connect and Renewal: ChatGPT/Codex.

import Foundation

/// What a package contains, as read without running or changing it.
public struct PackageReport: Codable, Equatable, Sendable {
    public struct Part: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case app, appExtension, framework }
        public let kind: Kind
        /// Relative to the app folder; empty for the app itself.
        public let path: String
        public let identifier: String
        public let executable: String?
        public let version: String?
        public let minimumOS: String?
        public let architectures: [String]
        /// App Store encryption: such a program can't run anywhere it wasn't bought for.
        public let encrypted: Bool
        public let signed: Bool
        public let entitlementKeys: [String]

        public init(kind: Kind, path: String, identifier: String, executable: String?, version: String?, minimumOS: String?,
                    architectures: [String], encrypted: Bool, signed: Bool, entitlementKeys: [String]) {
            self.kind = kind; self.path = path; self.identifier = identifier; self.executable = executable
            self.version = version; self.minimumOS = minimumOS; self.architectures = architectures
            self.encrypted = encrypted; self.signed = signed; self.entitlementKeys = entitlementKeys
        }
    }

    public let digest: PackageDigest
    public let appFolder: String
    public let name: String
    public let parts: [Part]
    /// Plain findings that affect how the app can be run.
    public let notes: [String]

    public init(digest: PackageDigest, appFolder: String, name: String, parts: [Part], notes: [String]) {
        self.digest = digest; self.appFolder = appFolder; self.name = name; self.parts = parts; self.notes = notes
    }

    public var app: Part { parts.first { $0.kind == .app }! }
}

public protocol ContainerEngineAPI: Sendable {
    /// Reads a package without changing it.
    func inspect(_ package: URL) throws -> PackageReport
    /// Which ways this package can run, and why not the others.
    func assess(_ report: PackageReport) -> [ExecutionMode: Result<Void, EngineError>]
}

public protocol SigningEngineAPI: Sendable {
    /// The identifiers each part gets for a team. Decided before anything is signed; nothing is created here.
    func plan(_ report: PackageReport, team: String, existing: [String: String]) throws -> [PlannedPart]
}

public protocol ConnectEngineAPI: Sendable {
    func devices() async throws -> [DeviceRecord]
    func install(_ plan: InstallPlan, signedPackage: URL) async throws -> InstallReceipt
}

public protocol RenewalEngineAPI: Sendable {
    func jobs() async throws -> [RenewalJob]
}

public protocol AccountEngineAPI: Sendable {
    func teams(session: AccountSessionRef) async throws -> [TeamRecord]
    func portalSnapshot(session: AccountSessionRef, team: String, at now: Date) async throws -> PortalSnapshot
    func certificates(session: AccountSessionRef, team: String) async throws -> [SigningIdentityRef]
    func profile(
        session: AccountSessionRef,
        team: String,
        installedIdentifier: String,
        devices: [DeviceRecord.ID],
        consent: AccountMutationConsent
    ) async throws -> ProfileMetadata
}

public protocol DataEngineAPI: Sendable {
    /// Captures or verifies a pre-update backup before an app replacement runs.
    func prepareBackup(for installation: Installation, at now: Date) async throws
    /// Verifies post-install data continuity and returns authoritative `DataEvidence`.
    func verifyContinuity(for installation: Installation, after receipt: InstallReceipt, at now: Date) async throws -> DataEvidence
}
