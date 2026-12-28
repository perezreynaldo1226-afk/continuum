import CryptoKit
import Foundation

// Offline pairing-record validation and install-compatibility evaluation for
// Continuum's computer-free bootstrap prototype.
//
// Grounded directly in pinned SideStore:
//   Dependencies/minimuxer/Common/PairingProtocol.swift
//   Dependencies/minimuxer/Common/PairingFile.swift
//
// SECURITY & PRIVACY:
//   - Never returns, logs, or persists raw private keys, escrow bags, or cert blobs.
//   - UDID, pairing identifier, rawDigest, and canonicalFingerprint are private
//     linkable metadata and are omitted from `description` / `redactedSummary`.
//   - Structural validation proves only plist shape; device authentication MUST
//     additionally succeed via `PairingDeviceVerifier` before any mutation.

enum VerifiedPairingProtocol: String, Codable, Equatable {
    case rppairing
    case lockdown
}

struct QualifiedOSBuild: Codable, Equatable, Hashable {
    let major: Int
    let minor: Int
    let patch: Int
    /// Exact build identifier (e.g., "24A100"). The device's build has to match it
    /// verbatim. Neither side may be missing: an unknown build is not qualified.
    let build: String

    init(major: Int, minor: Int, patch: Int, build: String) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.build = build
    }

    func matches(os: OperatingSystemVersion, build actualBuild: String?) -> Bool {
        guard os.majorVersion == major,
              os.minorVersion == minor,
              os.patchVersion == patch else {
            return false
        }
        let required = build.trimmingCharacters(in: .whitespacesAndNewlines)
        let actual = actualBuild?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !required.isEmpty && actual == required
    }
}

enum PairingValidationError: Error, Equatable {
    case unreadable
    case tooLarge
    case invalidPlist
    case ambiguousFormat
    case unexpectedKeys(protocolType: VerifiedPairingProtocol, keys: [String])
    case missingKeys(protocolType: VerifiedPairingProtocol, keys: [String])
    case invalidFieldType(protocolType: VerifiedPairingProtocol, key: String)
    case emptyField(protocolType: VerifiedPairingProtocol, key: String)
    case udidMismatch
    case unsupportedForOS(protocolType: VerifiedPairingProtocol, osMajor: Int)
}

/// Secret-free summary returned after validating a pairing record.
/// Note: `udid`, `identifier`, `rawDigest`, and `canonicalFingerprint` are private
/// linkable metadata — never emit them into diagnostics or exported logs.
struct ValidatedPairingMetadata: Codable, Equatable, CustomStringConvertible {
    let protocolType: VerifiedPairingProtocol
    /// SHA-256 hex digest of the exact raw imported bytes (binds every byte, not just filtered keys).
    let rawDigest: String
    /// SHA-256 hex digest of the canonicalized XML plist bytes (approved keys only).
    let canonicalFingerprint: String
    /// Device UDID for `.lockdown` records; `nil` for `.rppairing` (which uses `identifier`).
    let udid: String?
    /// Pairing identifier for `.rppairing` records; `nil` for `.lockdown`.
    let identifier: String?
    /// True only when `.lockdown` UDID matched an explicit `expectedUDID`.
    let udidVerifiedLocally: Bool
    let keyCount: Int

    var redactedSummary: String {
        "Pairing(protocol: \(protocolType.rawValue), keys: \(keyCount), udidVerifiedLocally: \(udidVerifiedLocally))"
    }

    var description: String { redactedSummary }
}

/// Proof returned by an injectable device-side pairing verifier adapter.
struct DevicePairingProof: Equatable, Codable {
    let verifiedRawDigest: String
    let protocolType: VerifiedPairingProtocol
    let authenticatedDeviceUDID: String
    let deviceAuthenticated: Bool
    let minimuxerConnected: Bool
}

protocol PairingDeviceVerifier {
    func verifyPairing(
        approvedBytes: Data,
        metadata: ValidatedPairingMetadata,
        expectedDeviceUDID: String
    ) throws -> DevicePairingProof
}

enum PairingRecordValidator {
    static let maxBytes = 256 * 1024

    // Exact required keys from pinned SideStore Common/PairingFile.swift.
    static let rppairingStringKeys: Set<String> = ["identifier"]
    static let rppairingDataKeys: Set<String> = ["private_key", "public_key"]
    static let rppairingRequiredKeys: Set<String> = rppairingStringKeys.union(rppairingDataKeys)

    static let lockdownStringKeys: Set<String> = ["WiFiMACAddress", "SystemBUID", "HostID", "UDID"]
    static let lockdownDataKeys: Set<String> = [
        "RootPrivateKey", "HostPrivateKey", "RootCertificate",
        "EscrowBag", "HostCertificate", "DeviceCertificate",
    ]
    static let lockdownRequiredKeys: Set<String> = lockdownStringKeys.union(lockdownDataKeys)

    /// Reads a regular, non-symlink pairing file bounded to `maxBytes` via `UpdateFile.read`.
    static func validateFile(
        at url: URL,
        preferred: VerifiedPairingProtocol? = nil,
        expectedUDID: String? = nil,
        os: OperatingSystemVersion? = nil,
        strictKeys: Bool = true
    ) throws -> ValidatedPairingMetadata {
        let data: Data
        do {
            data = try UpdateFile.read(url, maxBytes: maxBytes)
        } catch {
            throw PairingValidationError.unreadable
        }
        return try validate(
            data: data,
            preferred: preferred,
            expectedUDID: expectedUDID,
            os: os,
            strictKeys: strictKeys
        )
    }

    static func validate(
        data: Data,
        preferred: VerifiedPairingProtocol? = nil,
        expectedUDID: String? = nil,
        os: OperatingSystemVersion? = nil,
        strictKeys: Bool = true
    ) throws -> ValidatedPairingMetadata {
        guard data.count <= maxBytes else { throw PairingValidationError.tooLarge }
        guard !data.isEmpty else { throw PairingValidationError.invalidPlist }
        guard let rawPlist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = rawPlist as? [String: Any] else {
            throw PairingValidationError.invalidPlist
        }

        let missingRP = rppairingRequiredKeys.filter { dict[$0] == nil }.sorted()
        let missingLockdown = lockdownRequiredKeys.filter { dict[$0] == nil }.sorted()
        let hasRP = missingRP.isEmpty
        let hasLockdown = missingLockdown.isEmpty

        let chosen: VerifiedPairingProtocol
        if let preferred {
            switch preferred {
            case .rppairing:
                guard hasRP else { throw PairingValidationError.missingKeys(protocolType: .rppairing, keys: missingRP) }
            case .lockdown:
                guard hasLockdown else { throw PairingValidationError.missingKeys(protocolType: .lockdown, keys: missingLockdown) }
            }
            chosen = preferred
        } else {
            if hasRP && hasLockdown { throw PairingValidationError.ambiguousFormat }
            if hasRP {
                chosen = .rppairing
            } else if hasLockdown {
                chosen = .lockdown
            } else {
                throw PairingValidationError.invalidPlist
            }
        }

        if let os, !isProtocolCompatible(chosen, with: os) {
            throw PairingValidationError.unsupportedForOS(protocolType: chosen, osMajor: os.majorVersion)
        }

        let allowedKeys: Set<String>
        let stringKeys: Set<String>
        let dataKeys: Set<String>
        switch chosen {
        case .rppairing:
            allowedKeys = rppairingRequiredKeys
            stringKeys = rppairingStringKeys
            dataKeys = rppairingDataKeys
        case .lockdown:
            allowedKeys = lockdownRequiredKeys
            stringKeys = lockdownStringKeys
            dataKeys = lockdownDataKeys
        }

        // Strict mode rejects unexpected extra keys so excluded fields cannot be smuggled in.
        if strictKeys {
            let unexpected = Set(dict.keys).subtracting(allowedKeys).sorted()
            if !unexpected.isEmpty {
                throw PairingValidationError.unexpectedKeys(protocolType: chosen, keys: unexpected)
            }
        }

        for key in stringKeys.sorted() {
            guard let value = dict[key] as? String else {
                throw PairingValidationError.invalidFieldType(protocolType: chosen, key: key)
            }
            if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw PairingValidationError.emptyField(protocolType: chosen, key: key)
            }
        }

        for key in dataKeys.sorted() {
            guard let value = dict[key] as? Data else {
                throw PairingValidationError.invalidFieldType(protocolType: chosen, key: key)
            }
            if value.isEmpty {
                throw PairingValidationError.emptyField(protocolType: chosen, key: key)
            }
        }

        let rawDigest = updateHex(SHA256.hash(data: data))
        let filtered = dict.filter { allowedKeys.contains($0.key) }
        guard let canonicalData = try? PropertyListSerialization.data(
            fromPropertyList: filtered,
            format: .xml,
            options: 0
        ) else {
            throw PairingValidationError.invalidPlist
        }
        let canonicalFingerprint = updateHex(SHA256.hash(data: canonicalData))

        switch chosen {
        case .lockdown:
            let udid = (filtered["UDID"] as! String).trimmingCharacters(in: .whitespacesAndNewlines)
            var matched = false
            if let expected = expectedUDID?.trimmingCharacters(in: .whitespacesAndNewlines), !expected.isEmpty {
                guard udid.lowercased() == expected.lowercased() else {
                    throw PairingValidationError.udidMismatch
                }
                matched = true
            }
            return ValidatedPairingMetadata(
                protocolType: .lockdown,
                rawDigest: rawDigest,
                canonicalFingerprint: canonicalFingerprint,
                udid: udid,
                identifier: nil,
                udidVerifiedLocally: matched,
                keyCount: filtered.count
            )
        case .rppairing:
            let identifier = (filtered["identifier"] as! String).trimmingCharacters(in: .whitespacesAndNewlines)
            return ValidatedPairingMetadata(
                protocolType: .rppairing,
                rawDigest: rawDigest,
                canonicalFingerprint: canonicalFingerprint,
                udid: nil,
                identifier: identifier,
                udidVerifiedLocally: false,
                keyCount: filtered.count
            )
        }
    }

    static func isProtocolCompatible(_ protocolType: VerifiedPairingProtocol, with os: OperatingSystemVersion) -> Bool {
        switch protocolType {
        case .rppairing:
            return os.majorVersion >= 17
        case .lockdown:
            return os.majorVersion > 0 && os.majorVersion < 17
        }
    }
}

/// Truthful initial-installation pathways. Never advertises universal computer-free support.
enum BootstrapMethod: String, Codable, Equatable {
    /// Experimental: App Store-hosted terminal + loopback + user-consented on-device pairing.
    case onDeviceLoopbackPairing
    /// Conditional: reuse an already-exported, trusted pairing record matching this device.
    case existingPairingImport
    /// Baseline required fallback: one-time setup using the user's own computer.
    case computerAssistedFallback

    var isExperimental: Bool { self == .onDeviceLoopbackPairing }
}

/// Explicitly approved team/identifier/App-Group mapping used to derive the canonical
/// target `CopyIdentity` strictly from a verified `UpdateManifest`.
struct BootstrapIdentityMapping: Codable, Equatable {
    let team: String
    let hostIdentifier: String
    let appGroups: Set<String>
    let otherCopyIdentifiers: Set<String>
    /// What each bundle has to be allowed to do, as "name=value". Checked against the
    /// profiles and the finished signature.
    var entitlements: [UpdateRole: Set<String>] = [:]
}

struct BootstrapCapability: Equatable {
    let os: OperatingSystemVersion
    let osBuild: String?
    /// Exact qualified full OS version/build tuples for experimental on-device loopback pairing.
    /// Defaults to empty (unverified), causing selection to fall back honestly.
    let qualifiedOnDevicePairingBuilds: Set<QualifiedOSBuild>
    let hasUserConsentedTerminal: Bool
    /// Only supplied when the user already owns a preflight-validated pairing record.
    let existingPairing: ValidatedPairingMetadata?
    let activeHostAppsOnDevice: Int
    let maxActiveAppSlots: Int
    let availableDiskBytes: Int64
    let requiredDiskBytes: Int64

    init(
        os: OperatingSystemVersion,
        osBuild: String? = nil,
        qualifiedOnDevicePairingBuilds: Set<QualifiedOSBuild> = [],
        hasUserConsentedTerminal: Bool = false,
        existingPairing: ValidatedPairingMetadata? = nil,
        activeHostAppsOnDevice: Int = 0,
        maxActiveAppSlots: Int = ExtensionInventory.freeAccountActiveAppLimit,
        availableDiskBytes: Int64,
        requiredDiskBytes: Int64
    ) {
        self.os = os
        self.osBuild = osBuild
        self.qualifiedOnDevicePairingBuilds = qualifiedOnDevicePairingBuilds
        self.hasUserConsentedTerminal = hasUserConsentedTerminal
        self.existingPairing = existingPairing
        self.activeHostAppsOnDevice = activeHostAppsOnDevice
        self.maxActiveAppSlots = maxActiveAppSlots
        self.availableDiskBytes = availableDiskBytes
        self.requiredDiskBytes = requiredDiskBytes
    }

    static func == (lhs: BootstrapCapability, rhs: BootstrapCapability) -> Bool {
        lhs.os.majorVersion == rhs.os.majorVersion
            && lhs.os.minorVersion == rhs.os.minorVersion
            && lhs.os.patchVersion == rhs.os.patchVersion
            && lhs.osBuild == rhs.osBuild
            && lhs.qualifiedOnDevicePairingBuilds == rhs.qualifiedOnDevicePairingBuilds
            && lhs.hasUserConsentedTerminal == rhs.hasUserConsentedTerminal
            && lhs.existingPairing == rhs.existingPairing
            && lhs.activeHostAppsOnDevice == rhs.activeHostAppsOnDevice
            && lhs.maxActiveAppSlots == rhs.maxActiveAppSlots
            && lhs.availableDiskBytes == rhs.availableDiskBytes
            && lhs.requiredDiskBytes == rhs.requiredDiskBytes
    }
}

enum CompatibilityStatus: Equatable {
    case compatible(method: BootstrapMethod)
    case compatibleWithFallback(method: BootstrapMethod, note: String)
    case incompatible(reasons: [String])
}

struct InstallCompatibilityReport: Equatable {
    let status: CompatibilityStatus
    let selectedMethod: BootstrapMethod
    let derivedTarget: CopyIdentity?
    let budgetEstimate: AppIDBudgetEstimate?
    let warnings: [String]
}

struct TargetDerivationError: Error, Equatable {
    let reasons: [String]
}

enum InstallCompatibilityEvaluator {
    /// Derives the canonical target `CopyIdentity` strictly from a verified `UpdateManifest`
    /// and explicit same-team `BootstrapIdentityMapping` (matching `UpdatePlan.make` suffix rules).
    static func deriveTargetIdentity(
        from manifest: UpdateManifest,
        mapping: BootstrapIdentityMapping
    ) -> Result<CopyIdentity, TargetDerivationError> {
        var errors: [String] = []
        let team = mapping.team.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostID = mapping.hostIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)

        if team.isEmpty {
            errors.append("Signing team identifier is missing.")
        }
        if !isUpdateIdentifier(hostID) {
            errors.append("Invalid host bundle identifier mapping.")
        }
        if mapping.appGroups.isEmpty || mapping.appGroups.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            errors.append("At least one valid App Group entitlement is required.")
        }

        let sortedBundles = manifest.bundles.sorted { $0.role < $1.role }
        let roleSet = Set(sortedBundles.map(\.role))
        if roleSet.count != sortedBundles.count {
            errors.append("Manifest contains duplicate bundle roles.")
        }
        if !roleSet.contains(.host) {
            errors.append("Manifest is missing the host bundle.")
        }
        if manifest.variant == .primary && !roleSet.contains(.liveProcess) {
            errors.append("Primary Continuum requires LiveProcess.appex for warm guest isolation.")
        }
        if manifest.variant == .secondary && sortedBundles.count != 1 {
            errors.append("Secondary copies must contain only the host bundle.")
        }

        guard errors.isEmpty else { return .failure(TargetDerivationError(reasons: errors)) }

        let otherLower = Set(mapping.otherCopyIdentifiers.map { $0.lowercased() })
        var seen = Set<String>()
        var derived: [InstalledBundle] = []
        for bundle in sortedBundles {
            let identifier = (bundle.role == .host) ? hostID : hostID + manifest.suffix(of: bundle)
            if !isUpdateIdentifier(identifier) {
                errors.append("Derived identifier is invalid for role \(bundle.role.rawValue).")
            }
            let lower = identifier.lowercased()
            if !seen.insert(lower).inserted || otherLower.contains(lower) {
                errors.append("Derived identifier collides with another bundle or installed copy.")
            }
            derived.append(InstalledBundle(
                role: bundle.role,
                identifier: identifier,
                appGroups: mapping.appGroups,
                usesHostProfile: false
            ))
        }

        guard errors.isEmpty else { return .failure(TargetDerivationError(reasons: errors)) }
        return .success(CopyIdentity(
            sequence: manifest.sequence,
            version: manifest.version,
            build: manifest.build,
            team: team,
            bundles: derived
        ))
    }

    static func evaluate(
        release: VerifiedRelease,
        mapping: BootstrapIdentityMapping,
        signer: UpdateSigner,
        portal: PortalSnapshot,
        pendingRequests: [UpdateJournal.Request],
        capability: BootstrapCapability,
        now: Date
    ) -> InstallCompatibilityReport {
        evaluate(
            release: release, target: deriveTargetIdentity(from: release.manifest, mapping: mapping), team: mapping.team,
            previous: nil, otherCopyIdentifiers: mapping.otherCopyIdentifiers, signer: signer, portal: portal,
            pendingRequests: pendingRequests, capability: capability, now: now
        )
    }

    /// `previous` is the installed copy that a repair keeps, and nil for a first installation.
    static func evaluate(
        release: VerifiedRelease,
        target: Result<CopyIdentity, TargetDerivationError>,
        team: String,
        previous: CopyIdentity?,
        otherCopyIdentifiers: Set<String>,
        signer: UpdateSigner,
        portal: PortalSnapshot,
        pendingRequests: [UpdateJournal.Request],
        capability: BootstrapCapability,
        now: Date
    ) -> InstallCompatibilityReport {
        var reasons: [String] = []
        var warnings: [String] = []

        // OS version vs release minimumOS (matching UpdateTrust.verify format).
        let neededParts = release.manifest.minimumOS.split(separator: ".").compactMap { Int($0) } + [0, 0]
        if neededParts.count >= 3 {
            let osTuple = (capability.os.majorVersion, capability.os.minorVersion, capability.os.patchVersion)
            if osTuple < (neededParts[0], neededParts[1], neededParts[2]) {
                reasons.append("Device OS \(capability.os.majorVersion).\(capability.os.minorVersion).\(capability.os.patchVersion) is older than required \(release.manifest.minimumOS).")
            }
        } else {
            reasons.append("Release minimumOS format is invalid.")
        }

        // Derive canonical target strictly from verified manifest + approved mapping.
        let derivedTarget: CopyIdentity?
        switch target {
        case .success(let target):
            derivedTarget = target
        case .failure(let targetErrors):
            derivedTarget = nil
            reasons.append(contentsOf: targetErrors.reasons)
        }

        // Signer certificate checks.
        if signer.team != team {
            reasons.append("Signing team does not match approved mapping team.")
        }
        if signer.certificateSerial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reasons.append("Signing certificate serial is missing.")
        }
        if !signer.hasPrivateKey {
            reasons.append("Signing certificate private key is missing.")
        }
        if signer.expiresAt <= now {
            reasons.append("Signing certificate has expired.")
        }

        // Disk capacity (non-negative bounds, no overflow).
        if capability.availableDiskBytes < 0 || capability.requiredDiskBytes < 0 {
            reasons.append("Device storage availability could not be determined safely.")
        } else if capability.availableDiskBytes < capability.requiredDiskBytes {
            reasons.append("Insufficient free device storage for verified staging and installation.")
        }

        // Reuse accepted Phase 4 AppIDBudgetEstimator when target derivation succeeded.
        var budget: AppIDBudgetEstimate?
        if let target = derivedTarget {
            let est = AppIDBudgetEstimator.estimate(AppIDBudgetRequest(
                variant: release.manifest.variant,
                target: target,
                previous: previous,
                otherCopyIdentifiers: otherCopyIdentifiers,
                activeHostAppsOnDevice: capability.activeHostAppsOnDevice,
                maxActiveAppSlots: capability.maxActiveAppSlots,
                portal: portal,
                pendingRequests: pendingRequests,
                now: now
            ))
            budget = est
            switch est.status {
            case .ready, .readyNoRegistrationsNeeded:
                break
            case .blockedActiveAppSlotLimit(let needed, let maxSlots):
                reasons.append("Active free-account app slots exceeded (\(needed) needed, \(maxSlots) max).")
            case .blockedIdentityMismatch(let idReasons):
                reasons.append(contentsOf: idReasons)
            case .blockedPortalUnusable:
                reasons.append("Apple Developer portal snapshot is stale, incomplete, or mismatched.")
            case .blockedAmbiguousRequests(let ids):
                reasons.append("Unresolved pending App ID request(s) must be checked before installing: \(ids.joined(separator: ", ")).")
            case .blockedCapacityUnknown:
                reasons.append("Remaining App ID capacity is unknown.")
            case .blockedInsufficientAppIDs(let needed, let remaining, _):
                reasons.append("Insufficient App IDs (\(needed) reserved/needed, \(remaining) remaining).")
            }
        }

        // Honest method selection: require exact qualified full OS/build tuple + consent for experimental path.
        let selectedMethod: BootstrapMethod
        var fallbackNote: String?
        let osQualified = capability.qualifiedOnDevicePairingBuilds.contains {
            $0.matches(os: capability.os, build: capability.osBuild)
        }

        if let pairing = capability.existingPairing {
            if PairingRecordValidator.isProtocolCompatible(pairing.protocolType, with: capability.os) {
                selectedMethod = .existingPairingImport
                if pairing.protocolType == .rppairing && !pairing.udidVerifiedLocally {
                    warnings.append("Remote Pairing record does not embed a UDID; live device authentication is required before mutation.")
                }
            } else {
                selectedMethod = .computerAssistedFallback
                fallbackNote = "Existing .\(pairing.protocolType.rawValue) pairing record is incompatible with iOS \(capability.os.majorVersion); create a fresh pairing using a computer."
            }
        } else if osQualified && capability.hasUserConsentedTerminal {
            selectedMethod = .onDeviceLoopbackPairing
            warnings.append("On-device loopback pairing is experimental and depends on user-consented terminal setup; keep computer-assisted setup available as a fallback.")
        } else {
            selectedMethod = .computerAssistedFallback
            if osQualified && !capability.hasUserConsentedTerminal {
                fallbackNote = "User consent for on-device terminal pairing is required; falling back to computer-assisted setup."
            } else {
                fallbackNote = "On-device pairing is not qualified for this exact iOS version/build; use computer-assisted setup."
            }
        }

        // Setup with a computer is never the silent result, whatever led to it.
        if selectedMethod == .computerAssistedFallback, fallbackNote == nil {
            fallbackNote = "Use computer-assisted setup."
        }

        let status: CompatibilityStatus
        if !reasons.isEmpty {
            status = .incompatible(reasons: reasons)
        } else if let fallbackNote {
            status = .compatibleWithFallback(method: selectedMethod, note: fallbackNote)
        } else {
            status = .compatible(method: selectedMethod)
        }

        return InstallCompatibilityReport(
            status: status,
            selectedMethod: selectedMethod,
            derivedTarget: derivedTarget,
            budgetEstimate: budget,
            warnings: warnings
        )
    }
}
