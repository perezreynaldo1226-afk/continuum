import CryptoKit
import Foundation

// Offline pairing-record validation and install-compatibility evaluation for
// Continuum's computer-free bootstrap prototype.
//
// Grounded directly in pinned SideStore:
//   Dependencies/minimuxer/Common/PairingProtocol.swift
//   Dependencies/minimuxer/Common/PairingFile.swift
//
// SECURITY: Never returns, logs, or persists raw private keys, escrow bags, or
// certificate blobs inside metadata or error values.

enum VerifiedPairingProtocol: String, Codable, Equatable {
    case rppairing
    case lockdown
}

enum PairingValidationError: Error, Equatable {
    case unreadable
    case tooLarge
    case invalidPlist
    case ambiguousFormat
    case missingKeys(protocolType: VerifiedPairingProtocol, keys: [String])
    case invalidFieldType(protocolType: VerifiedPairingProtocol, key: String)
    case emptyField(protocolType: VerifiedPairingProtocol, key: String)
    case udidMismatch
    case unsupportedForOS(protocolType: VerifiedPairingProtocol, osMajor: Int)
}

/// Secret-free summary returned after validating a pairing record.
struct ValidatedPairingMetadata: Codable, Equatable {
    let protocolType: VerifiedPairingProtocol
    /// SHA-256 hex digest of the canonicalized XML plist bytes (never the raw secrets).
    let fingerprint: String
    /// Device UDID for `.lockdown` records; `nil` for `.rppairing` (which uses `identifier`).
    let udid: String?
    /// Pairing identifier for `.rppairing` records; `nil` for `.lockdown`.
    let identifier: String?
    /// True only when `.lockdown` UDID matched an explicit `expectedUDID`.
    /// `.rppairing` does not embed a UDID, so callers must verify identity on-device.
    let udidVerifiedLocally: Bool
    let keyCount: Int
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
        os: OperatingSystemVersion? = nil
    ) throws -> ValidatedPairingMetadata {
        let data: Data
        do {
            data = try UpdateFile.read(url, maxBytes: maxBytes)
        } catch {
            throw PairingValidationError.unreadable
        }
        return try validate(data: data, preferred: preferred, expectedUDID: expectedUDID, os: os)
    }

    static func validate(
        data: Data,
        preferred: VerifiedPairingProtocol? = nil,
        expectedUDID: String? = nil,
        os: OperatingSystemVersion? = nil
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

        // Canonicalize to allowed keys only with sorted XML keys for a stable secret-free fingerprint.
        let filtered = dict.filter { allowedKeys.contains($0.key) }
        guard let canonicalData = try? PropertyListSerialization.data(
            fromPropertyList: filtered,
            format: .xml,
            options: 0
        ) else {
            throw PairingValidationError.invalidPlist
        }
        let fingerprint = updateHex(SHA256.hash(data: canonicalData))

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
                fingerprint: fingerprint,
                udid: udid,
                identifier: nil,
                udidVerifiedLocally: matched,
                keyCount: filtered.count
            )
        case .rppairing:
            let identifier = (filtered["identifier"] as! String).trimmingCharacters(in: .whitespacesAndNewlines)
            return ValidatedPairingMetadata(
                protocolType: .rppairing,
                fingerprint: fingerprint,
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

struct BootstrapCapability: Equatable {
    let os: OperatingSystemVersion
    /// Explicitly qualified OS major versions for experimental on-device loopback pairing.
    /// Defaults to empty (unverified), causing selection to fall back honestly.
    let verifiedOnDevicePairingMajorVersions: Set<Int>
    let hasUserConsentedTerminal: Bool
    let existingPairing: ValidatedPairingMetadata?
    let activeHostAppsOnDevice: Int
    let maxActiveAppSlots: Int
    let availableDiskBytes: Int64
    let requiredDiskBytes: Int64

    init(
        os: OperatingSystemVersion,
        verifiedOnDevicePairingMajorVersions: Set<Int> = [],
        hasUserConsentedTerminal: Bool = false,
        existingPairing: ValidatedPairingMetadata? = nil,
        activeHostAppsOnDevice: Int = 0,
        maxActiveAppSlots: Int = ExtensionInventory.freeAccountActiveAppLimit,
        availableDiskBytes: Int64,
        requiredDiskBytes: Int64
    ) {
        self.os = os
        self.verifiedOnDevicePairingMajorVersions = verifiedOnDevicePairingMajorVersions
        self.hasUserConsentedTerminal = hasUserConsentedTerminal
        self.existingPairing = existingPairing
        self.activeHostAppsOnDevice = activeHostAppsOnDevice
        self.maxActiveAppSlots = maxActiveAppSlots
        self.availableDiskBytes = availableDiskBytes
        self.requiredDiskBytes = requiredDiskBytes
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
    let budgetEstimate: AppIDBudgetEstimate
    let warnings: [String]
}

enum InstallCompatibilityEvaluator {
    static func evaluate(
        release: VerifiedRelease,
        target: CopyIdentity,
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

        // Variant & LiveProcess consistency.
        let roles = Set(target.bundles.map(\.role))
        if release.manifest.variant == .primary && !roles.contains(.liveProcess) {
            reasons.append("Primary Continuum requires LiveProcess.appex for warm guest isolation.")
        }
        if release.manifest.variant == .secondary && target.bundles.count != 1 {
            reasons.append("Secondary copies must contain only the host bundle.")
        }

        // Signer certificate checks.
        if signer.team != target.team {
            reasons.append("Signing team does not match target identity team.")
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

        // Reuse Phase 4 AppIDBudgetEstimator for active app slot + App ID quota + pending requests.
        let budget = AppIDBudgetEstimator.estimate(AppIDBudgetRequest(
            variant: release.manifest.variant,
            target: target,
            previous: nil,
            activeHostAppsOnDevice: capability.activeHostAppsOnDevice,
            maxActiveAppSlots: capability.maxActiveAppSlots,
            portal: portal,
            pendingRequests: pendingRequests,
            now: now
        ))

        switch budget.status {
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

        // Honest method selection: never advertise unverified OS versions as computer-free.
        let selectedMethod: BootstrapMethod
        var fallbackNote: String?

        if let pairing = capability.existingPairing {
            if PairingRecordValidator.isProtocolCompatible(pairing.protocolType, with: capability.os) {
                selectedMethod = .existingPairingImport
                if pairing.protocolType == .rppairing && !pairing.udidVerifiedLocally {
                    warnings.append("Remote Pairing record does not embed a UDID; verify device match during pairing handoff.")
                }
            } else {
                selectedMethod = .computerAssistedFallback
                fallbackNote = "Existing .\(pairing.protocolType.rawValue) pairing record is incompatible with iOS \(capability.os.majorVersion); create a fresh pairing using a computer."
            }
        } else if capability.verifiedOnDevicePairingMajorVersions.contains(capability.os.majorVersion)
                    && capability.hasUserConsentedTerminal {
            selectedMethod = .onDeviceLoopbackPairing
            warnings.append("On-device loopback pairing is experimental and depends on user-consented terminal setup; keep computer-assisted setup available as a fallback.")
        } else {
            selectedMethod = .computerAssistedFallback
            if capability.verifiedOnDevicePairingMajorVersions.contains(capability.os.majorVersion) && !capability.hasUserConsentedTerminal {
                fallbackNote = "User consent for on-device terminal pairing is required; falling back to computer-assisted setup."
            } else {
                fallbackNote = "On-device pairing is not qualified for iOS \(capability.os.majorVersion); use computer-assisted setup."
            }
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
            budgetEstimate: budget,
            warnings: warnings
        )
    }
}
