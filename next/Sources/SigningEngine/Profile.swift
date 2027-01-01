// Provisioning profiles: what one allows, read from its signed contents, and the entitlements a part is signed with.
// A profile is accepted only if the shared reader (ContinuumPackage.ProfileClaims) accepts it first, and whether it
// fits a signing (team, exact app, device, certificate, validity) is that reader's `mismatches`, not a second rule.

import ContinuumCore
import ContinuumPackage
import CryptoKit
import Foundation
#if os(macOS)
import Security
#endif

public struct Profile: Sendable {
    public let metadata: ProfileMetadata
    /// The profile's entitlements, exactly as it grants them.
    public let entitlements: [String: PlistValue]
    /// DER of each developer certificate the profile allows.
    public let certificates: [Data]
    public let devices: [String]
    /// The profile file as it is, to embed as embedded.mobileprovision.
    public let data: Data
    /// The shared reader's claims, which every fit check goes through.
    public let claims: ProfileClaims
    private let plistData: Data

    /// Reads the plist inside a profile (the CMS content; see `decode` for the envelope).
    public init(plist: Data, file: Data) throws {
        func bad(_ why: String) -> EngineError { EngineError(.signing, .profile, "The profile can't be used: \(why).") }
        do { claims = try ProfileClaims.readDecodedPayload(plist) } catch {
            throw bad(error as? ProfileProblem == .unsuitable ? "it is for all devices, not listed ones" : "the shared reader refuses it")
        }
        plistData = plist
        guard let root = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any] else { throw bad("unreadable") }
        guard let uuid = root["UUID"] as? String,
              let teams = root["TeamIdentifier"] as? [String], teams.count == 1, let team = teams.first,
              let expires = root["ExpirationDate"] as? Date,
              let entitlements = root["Entitlements"] as? [String: Any],
              let applicationIdentifier = entitlements["application-identifier"] as? String,
              applicationIdentifier.hasPrefix(team + "."),
              let certificates = root["DeveloperCertificates"] as? [Data], !certificates.isEmpty else {
            throw bad("a required field is missing")
        }
        guard entitlements["com.apple.developer.team-identifier"].map({ $0 as? String == team }) ?? true else { throw bad("two teams") }
        let devices = root["ProvisionedDevices"] as? [String] ?? []
        self.entitlements = try entitlements.mapValues { try PlistValue($0) }
        self.certificates = certificates
        self.devices = devices
        self.data = file
        metadata = ProfileMetadata(uuid: uuid, team: team, applicationIdentifier: applicationIdentifier, expiresAt: expires,
                                   certificateSerials: certificates.compactMap(Self.serial), deviceCount: devices.count,
                                   entitlementKeys: entitlements.keys.sorted())
    }

    /// Why this profile can't sign `identifier` with `certificate` for `device` now, in the shared reader's terms
    /// (empty when it fits). Entitlements: signing uses exactly what the profile grants (`entitlements(for:)`), and the
    /// signed result is read back and compared with that, so the shared reader's request check isn't applied here.
    /// Its rule refuses wildcard groups in a request, and real profiles grant `TEAM.*` keychain groups.
    public func mismatches(signing identifier: String, certificate: Data, device: String, now: Date = Date(),
                           minimumValidity: TimeInterval = 0) -> [ProfileMismatch] {
        let granted = (try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])?["Entitlements"]
        let request = (granted as? [String: Any]).flatMap { try? PropertyListSerialization.data(fromPropertyList: $0, format: .binary, options: 0) } ?? Data()
        let expectation = ProfileExpectation(team: metadata.team, applicationIdentifier: metadata.team + "." + identifier, device: device,
                                             certificateSHA256: SHA256.hash(data: certificate).map { String(format: "%02x", $0) }.joined(),
                                             requestedEntitlements: request)
        var found = claims.mismatches(for: expectation, now: now, minimumValidity: minimumValidity).filter { $0 != .entitlements }
        if !covers(identifier), !found.contains(.appIdentifier) { found.append(.appIdentifier) }
        return found
    }

    /// The identifier the profile is for, without the team.
    public var identifier: String { String(metadata.applicationIdentifier.dropFirst(metadata.team.count + 1)) }

    /// Only an explicit profile for exactly this identifier; wildcard profiles aren't used (the Connect preflight
    /// requires the same).
    public func covers(_ identifier: String) -> Bool { !self.identifier.contains("*") && self.identifier == identifier }

    /// The reference Connect and Renewal compare against profiles: same serial format as `metadata.certificateSerials`.
    public static func identity(certificate der: Data, team: String, keyReference: String) throws -> SigningIdentityRef {
        #if os(macOS)
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData), let serial = serial(der) else {
            throw EngineError(.signing, .identity, "The signing certificate can't be read.")
        }
        var expires = Date.distantPast
        if let values = SecCertificateCopyValues(certificate, [kSecOIDX509V1ValidityNotAfter] as CFArray, nil) as? [CFString: Any],
           let entry = values[kSecOIDX509V1ValidityNotAfter] as? [CFString: Any], let seconds = entry[kSecPropertyKeyValue] as? Double {
            expires = Date(timeIntervalSinceReferenceDate: seconds)
        }
        guard expires > Date() else { throw EngineError(.signing, .identity, "The signing certificate has expired or has no date.") }
        return SigningIdentityRef(team: team, certificateSerial: serial, expiresAt: expires, keyReference: keyReference)
        #else
        throw EngineError(.signing, .identity, "Reading certificates is Mac-only for now.")
        #endif
    }

    /// The entitlements to sign `identifier` with: the profile's, with the application identifier made exact.
    /// This is the rule the installed Continuum's setup uses, so both sign the same way.
    public func entitlements(for identifier: String) throws -> [String: PlistValue] {
        guard covers(identifier) else {
            throw EngineError(.signing, .profile, "The profile for \(self.identifier) doesn't cover \(identifier).")
        }
        var out = entitlements
        out["application-identifier"] = .string(metadata.team + "." + identifier)
        return out
    }

    static func serial(_ der: Data) -> String? {
        #if os(macOS)
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let serial = SecCertificateCopySerialNumberData(certificate, nil) as Data? else { return nil }
        return serial.map { String(format: "%02x", $0) }.joined()
        #else
        return nil
        #endif
    }

    #if os(macOS)
    /// Opens a profile file: checks its CMS signature and returns its plist.
    public static func decode(_ file: Data) throws -> Data {
        var decoder: CMSDecoder?
        guard CMSDecoderCreate(&decoder) == errSecSuccess, let decoder,
              file.withUnsafeBytes({ CMSDecoderUpdateMessage(decoder, $0.baseAddress!, file.count) }) == errSecSuccess,
              CMSDecoderFinalizeMessage(decoder) == errSecSuccess else {
            throw EngineError(.signing, .profile, "The profile isn't a signed profile.")
        }
        var status = CMSSignerStatus.unsigned
        var content: CFData?
        guard CMSDecoderCopySignerStatus(decoder, 0, SecPolicyCreateBasicX509(), true, &status, nil, nil) == errSecSuccess,
              status == .valid, CMSDecoderCopyContent(decoder, &content) == errSecSuccess, let content else {
            throw EngineError(.signing, .profile, "The profile's signature isn't valid.")
        }
        return content as Data
    }
    #endif
}

/// A property-list value that is Sendable and comparable, for entitlements.
public indirect enum PlistValue: Equatable, Sendable {
    case string(String), bool(Bool), integer(Int), array([PlistValue]), dictionary([String: PlistValue])

    init(_ value: Any) throws {
        switch value {
        case let value as String: self = .string(value)
        case let value as NSNumber where CFGetTypeID(value) == CFBooleanGetTypeID(): self = .bool(value.boolValue)
        case let value as NSNumber: self = .integer(value.intValue)
        case let value as [Any]: self = .array(try value.map(PlistValue.init))
        case let value as [String: Any]: self = .dictionary(try value.mapValues(PlistValue.init))
        default: throw EngineError(.signing, .profile, "An entitlement has a value of an unsupported kind.")
        }
    }

    public var object: Any {
        switch self {
        case .string(let v): return v
        case .bool(let v): return v
        case .integer(let v): return v
        case .array(let v): return v.map(\.object)
        case .dictionary(let v): return v.mapValues(\.object)
        }
    }
}
