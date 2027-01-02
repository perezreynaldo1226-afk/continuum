// The shared contracts of Continuum Next, version 1. Every engine reads and writes these, on iOS and macOS alike.
// They hold references to secrets (a keychain label, a certificate serial), never the secrets themselves.
// Adding an optional field keeps the version; changing or removing one needs a new version.

import Foundation

public enum ContractVersion {
    public static let current = 1
}

// MARK: Apps

/// How an app runs: installed on the device as its own app, or hosted inside Continuum.
public enum ExecutionMode: String, Codable, Sendable {
    case native, hosted
}

/// What a package was, exactly: its size and SHA-256.
public struct PackageDigest: Codable, Hashable, Sendable {
    public let size: Int
    public let sha256: String
    public init(size: Int, sha256: String) { self.size = size; self.sha256 = sha256 }
}

/// One app as Continuum knows it, across devices. `id` stays the same through updates and renewals.
public struct AppRecord: Codable, Equatable, Identifiable, Sendable {
    public var schema = ContractVersion.current
    public let id: UUID
    public var name: String
    /// The identifier the package itself declares, before any renaming for a team.
    public var bundleIdentifier: String
    public var version: String
    public var source: PackageDigest
    public var mode: ExecutionMode
    public var installations: [Installation]

    public init(id: UUID = UUID(), name: String, bundleIdentifier: String, version: String, source: PackageDigest,
                mode: ExecutionMode, installations: [Installation] = []) {
        self.id = id; self.name = name; self.bundleIdentifier = bundleIdentifier; self.version = version
        self.source = source; self.mode = mode; self.installations = installations
    }
}

/// Where one app is on one device, under which identity, and where its data lives.
public struct Installation: Codable, Equatable, Sendable {
    public enum DataLocation: Codable, Equatable, Sendable {
        /// The app's own iOS data container. It is kept as long as the installed identifier stays the same.
        case nativeContainer
        /// A folder inside Continuum's own storage, relative to its root.
        case hosted(folder: String)
    }

    public let device: DeviceRecord.ID
    /// The identifier on the device, after renaming for the team (the host part; extensions follow it).
    public var installedIdentifier: String
    public var team: String?
    public var installedAt: Date
    public var expiresAt: Date?
    public var data: DataLocation
    /// What was seen of the app's data after the last install or renewal (for Sentinel: its token and open count).
    /// Identifiers alone don't prove the data was kept.
    public var dataEvidence: DataEvidence?

    public init(device: DeviceRecord.ID, installedIdentifier: String, team: String?, installedAt: Date,
                expiresAt: Date?, data: DataLocation, dataEvidence: DataEvidence? = nil) {
        self.device = device; self.installedIdentifier = installedIdentifier; self.team = team
        self.installedAt = installedAt; self.expiresAt = expiresAt; self.data = data; self.dataEvidence = dataEvidence
    }
}

/// A marker read from an app's data before and after an operation.
public struct DataEvidence: Codable, Equatable, Sendable {
    public let tokenBefore: String?
    public let countBefore: Int?
    public let tokenAfter: String
    public let countAfter: Int
    public let readAt: Date

    public init(tokenBefore: String?, countBefore: Int?, tokenAfter: String, countAfter: Int, readAt: Date) {
        self.tokenBefore = tokenBefore; self.countBefore = countBefore; self.tokenAfter = tokenAfter
        self.countAfter = countAfter; self.readAt = readAt
    }

    /// The same data carried on: the same token, and the count went up from where it was.
    public var kept: Bool {
        guard let tokenBefore, let countBefore else { return false }
        return tokenBefore == tokenAfter && countAfter > countBefore
    }
}

// MARK: Devices

public struct DeviceRecord: Codable, Equatable, Identifiable, Sendable {
    public enum Transport: String, Codable, Sendable { case usb, network, local }
    public struct ID: Codable, Hashable, Sendable {
        /// An opaque reference the Connect engine resolves; not necessarily the hardware identifier.
        public let value: String
        public init(_ value: String) { self.value = value }
    }

    public var schema = ContractVersion.current
    public let id: ID
    public var name: String
    public var osVersion: String
    public var transports: [Transport]

    public init(id: ID, name: String, osVersion: String, transports: [Transport]) {
        self.id = id; self.name = name; self.osVersion = osVersion; self.transports = transports
    }
}

// MARK: Signing

/// A signing certificate Continuum may use. The key stays where `keyReference` says; this is only a reference.
public struct SigningIdentityRef: Codable, Hashable, Sendable {
    public let team: String
    public let certificateSerial: String
    public let expiresAt: Date
    /// Where the private key is (for example a keychain label). Never the key.
    public let keyReference: String

    public init(team: String, certificateSerial: String, expiresAt: Date, keyReference: String) {
        self.team = team; self.certificateSerial = certificateSerial; self.expiresAt = expiresAt; self.keyReference = keyReference
    }
}

/// What a provisioning profile allows, as read from it.
public struct ProfileMetadata: Codable, Equatable, Sendable {
    public let uuid: String
    public let team: String
    /// "TEAM.identifier", exactly as the profile states it.
    public let applicationIdentifier: String
    public let expiresAt: Date
    public let certificateSerials: [String]
    public let deviceCount: Int
    public let entitlementKeys: [String]

    public init(uuid: String, team: String, applicationIdentifier: String, expiresAt: Date, certificateSerials: [String],
                deviceCount: Int, entitlementKeys: [String]) {
        self.uuid = uuid; self.team = team; self.applicationIdentifier = applicationIdentifier; self.expiresAt = expiresAt
        self.certificateSerials = certificateSerials; self.deviceCount = deviceCount; self.entitlementKeys = entitlementKeys
    }
}

// MARK: Installing

/// One part of a package (the app or an extension) and what it becomes on the device.
public struct PlannedPart: Codable, Equatable, Sendable {
    /// Relative to the app folder; empty for the app itself.
    public let path: String
    public let originalIdentifier: String
    public let installedIdentifier: String
    public let profile: ProfileMetadata?

    public init(path: String, originalIdentifier: String, installedIdentifier: String, profile: ProfileMetadata?) {
        self.path = path; self.originalIdentifier = originalIdentifier; self.installedIdentifier = installedIdentifier
        self.profile = profile
    }
}

/// What will be done, decided before anything is done. Engines act on a plan the owner has seen.
public struct InstallPlan: Codable, Equatable, Identifiable, Sendable {
    public var schema = ContractVersion.current
    public let id: UUID
    public let app: AppRecord.ID
    public let source: PackageDigest
    public let device: DeviceRecord.ID
    public let mode: ExecutionMode
    public let identity: SigningIdentityRef?
    public let parts: [PlannedPart]
    /// Replaces an installation with the same identifier, keeping its data.
    public let replacesExisting: Bool
    /// The route the owner chose. Never substituted silently.
    public var transport: DeviceRecord.Transport?
    /// The signed package that will be sent, separate from `source`. Set once it is signed.
    public var signedPackage: PackageDigest?

    public init(id: UUID = UUID(), app: AppRecord.ID, source: PackageDigest, device: DeviceRecord.ID, mode: ExecutionMode,
                identity: SigningIdentityRef?, parts: [PlannedPart], replacesExisting: Bool,
                transport: DeviceRecord.Transport? = nil, signedPackage: PackageDigest? = nil) {
        self.id = id; self.app = app; self.source = source; self.device = device; self.mode = mode
        self.identity = identity; self.parts = parts; self.replacesExisting = replacesExisting
        self.transport = transport; self.signedPackage = signedPackage
    }
}

/// What was done, as read back afterwards.
public struct InstallReceipt: Codable, Equatable, Sendable {
    public var schema = ContractVersion.current
    public let plan: InstallPlan.ID
    public let completedAt: Date
    /// The signed package that was sent.
    public let sent: PackageDigest
    /// Identifiers the device reports as installed afterwards.
    public let readBack: [String]
    /// Whether it happened. `unknown` means the connection broke after sending: check before retrying.
    public var outcome: Outcome?
    /// The earliest profile or certificate expiry the device reports for the installed parts.
    public var profileExpiry: Date?

    public enum Outcome: String, Codable, Sendable { case notDispatched, unknown, confirmed }

    public init(plan: InstallPlan.ID, completedAt: Date, sent: PackageDigest, readBack: [String],
                outcome: Outcome? = nil, profileExpiry: Date? = nil) {
        self.plan = plan; self.completedAt = completedAt; self.sent = sent; self.readBack = readBack
        self.outcome = outcome; self.profileExpiry = profileExpiry
    }
}

// MARK: Renewal

public struct RenewalJob: Codable, Equatable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable { case scheduled, running, done, failed, needsOwner }

    public var schema = ContractVersion.current
    public let id: UUID
    public let app: AppRecord.ID
    public let device: DeviceRecord.ID
    /// Renew before this; iOS decides when background work actually runs.
    public var due: Date
    public var state: State
    public var lastError: EngineError?

    public init(id: UUID = UUID(), app: AppRecord.ID, device: DeviceRecord.ID, due: Date, state: State = .scheduled,
                lastError: EngineError? = nil) {
        self.id = id; self.app = app; self.device = device; self.due = due; self.state = state; self.lastError = lastError
    }
}

// MARK: Releases of Continuum itself

/// A release of Continuum, as its signed record states it (signature checking belongs to the Renewal engine).
public struct ReleaseManifest: Codable, Equatable, Sendable {
    public let sequence: Int
    public let version: String
    public let artifact: PackageDigest
    public let notes: [String]

    public init(sequence: Int, version: String, artifact: PackageDigest, notes: [String]) {
        self.sequence = sequence; self.version = version; self.artifact = artifact; self.notes = notes
    }
}

// MARK: Errors and capabilities

/// An error any engine can report, in terms the owner can act on.
public struct EngineError: Error, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case invalidPackage, unsupported, needsOwner, identity, profile, device, transport, interrupted, internalFailure
    }

    public let engine: EngineKind
    public let kind: Kind
    public let message: String
    /// Whether anything on a device or an account was changed before the error.
    public let changedSomething: Bool

    public init(_ engine: EngineKind, _ kind: Kind, _ message: String, changedSomething: Bool = false) {
        self.engine = engine; self.kind = kind; self.message = message; self.changedSomething = changedSomething
    }
}

public enum EngineKind: String, Codable, Sendable { case container, signing, connect, renewal, account, data, library }

/// How far one capability has been shown to work. Nothing is reported as more than it is.
public struct EngineCapability: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case unavailable, simulated, macOnly, deviceTested
    }

    public let engine: EngineKind
    public let name: String
    public let status: Status
    public let note: String

    public init(_ engine: EngineKind, _ name: String, _ status: Status, _ note: String) {
        self.engine = engine; self.name = name; self.status = status; self.note = note
    }
}
