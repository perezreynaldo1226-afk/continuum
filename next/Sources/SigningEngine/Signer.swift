// Full bundle signing with Continuum's own signer (ContinuumPackage.BundleSigner): each part signed inside-out with
// its own profile and entitlements, by a key that stays where it is (the keychain). Then the result is read back
// and checked against the plan with Continuum's own reader. No codesign: the same code signs on the iPhone. Only
// packing the signed app into a package is Mac-only for now (ditto).

import ContainerEngine
import ContinuumCore
import ContinuumPackage
import CryptoKit
import Foundation
import Security

public protocol Tool: Sendable {
    /// Runs a program and returns its exit status and standard output.
    func run(_ program: String, _ arguments: [String]) throws -> (status: Int32, output: Data)
}

#if os(macOS)
public struct SystemTool: Tool {
    public init() {}
    public func run(_ program: String, _ arguments: [String]) throws -> (status: Int32, output: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }
}
#endif

public struct SignedPackage: Sendable {
    public let package: URL
    public let digest: PackageDigest
    public let parts: [PlannedPart]
}

/// A signing identity in the keychain, used without its key ever leaving it.
public enum KeychainSigningKey {
    /// The identity whose certificate has this SHA-1 (as `security find-identity` lists it), as a signer's key.
    /// `dataProtection`: look only in the app's own (data-protection) keychain, where IdentityStore keeps identities.
    public static func find(sha1: String, team: String, dataProtection: Bool = false) throws -> BundleSigner.Key {
        func refuse(_ why: String) -> EngineError { EngineError(.signing, .identity, why) }
        var query: [CFString: Any] = [kSecClass: kSecClassIdentity, kSecMatchLimit: kSecMatchLimitAll, kSecReturnRef: true]
        #if os(macOS)
        if dataProtection { query[kSecUseDataProtectionKeychain] = true }
        #endif
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw refuse("The keychain can't be read (\(status)).") }
        for identity in (found as? [SecIdentity]) ?? [] {
            var certificate: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else { continue }
            let der = SecCertificateCopyData(certificate) as Data
            guard Insecure.SHA1.hash(data: der).map({ String(format: "%02X", $0) }).joined() == sha1.uppercased() else { continue }
            var key: SecKey?, name: CFString?
            guard SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key,
                  SecCertificateCopyCommonName(certificate, &name) == errSecSuccess, let name else { throw refuse("The identity's key or name can't be used.") }
            return BundleSigner.Key(certificates: [der], certificateName: name as String, team: team) { data in
                var error: Unmanaged<CFError>?
                guard let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, data as CFData, &error) else {
                    throw error!.takeRetainedValue()
                }
                return signature as Data
            }
        }
        throw refuse("No signing identity in the keychain has that certificate.")
    }
}

extension SigningEngine {
    /// `key`: the signing key (its first certificate is the signing certificate).
    /// `profiles`: installed identifier → profile. Every planned part needs one.
    /// `device`: the UDID the app is signed for; every profile must list it. `minimumValidity`: how long every profile
    /// must still be valid for. Nothing is written until every check passes.
    public func sign(_ prepared: PreparedBundle, report: PackageReport, key: BundleSigner.Key, profiles: [String: Profile],
                     device: String, now: Date = Date(), minimumValidity: TimeInterval = 0) throws -> [PlannedPart] {
        func refuse(_ why: String) -> EngineError { EngineError(.signing, .identity, why) }
        guard let certificate = key.certificates.first else { throw refuse("The signing key has no certificate.") }
        try verifyPrepared(app: prepared.app, plan: prepared.parts)
        guard profiles.values.contains(where: { $0.certificates.contains(certificate) }) else { throw refuse("No profile allows this certificate.") }

        var planned: [PlannedPart] = []
        var entitlements: [String: Data] = [:]
        for part in prepared.parts {
            guard let profile = profiles[part.installedIdentifier] else { throw refuse("No profile for \(part.installedIdentifier).") }
            let problems = profile.mismatches(signing: part.installedIdentifier, certificate: certificate, device: device,
                                              now: now, minimumValidity: minimumValidity)
            guard problems.isEmpty else {
                throw refuse("The profile for \(part.installedIdentifier) doesn't fit: \(problems.map(\.rawValue).joined(separator: ", ")).")
            }
            entitlements[part.path] = try PropertyListSerialization.data(
                fromPropertyList: try profile.entitlements(for: part.installedIdentifier).mapValues(\.object), format: .xml, options: 0)
            planned.append(PlannedPart(path: part.path, originalIdentifier: part.originalIdentifier,
                                       installedIdentifier: part.installedIdentifier, profile: profile.metadata))
        }
        let teams = Set(planned.compactMap { $0.profile?.team })
        guard teams.count == 1 else { throw refuse("The profiles are for \(teams.count) teams; they must all be one team's.") }
        guard teams.first == key.team else { throw refuse("The profiles are for team \(teams.first ?? "?"), not the key's \(key.team).") }

        // Every check passed: only now is anything written.
        for part in planned {
            let folder = part.path.isEmpty ? prepared.app : prepared.app.appendingPathComponent(part.path)
            try profiles[part.installedIdentifier]!.data.write(to: folder.appendingPathComponent("embedded.mobileprovision"))
        }
        do { try BundleSigner.sign(bundle: prepared.app, entitlements: entitlements, key: key, now: now) } catch let problem as BundleSigner.Problem {
            throw refuse("Signing failed: \(problem.reason)")
        }
        try verifySigned(app: prepared.app, report: report, parts: planned, profiles: profiles, certificate: certificate)
        return planned
    }

    /// Reads the signed app back: each part's identifier, profile and entitlements against the plan, then every hash
    /// and seal of every part and framework, the files on disk against each seal, and that each is signed with `certificate` (on the Mac, with its CMS
    /// signature verified; on iOS, for now, only the certificate it carries).
    public func verifySigned(app: URL, report: PackageReport, parts: [PlannedPart], profiles: [String: Profile], certificate: Data) throws {
        func fail(_ why: String) -> EngineError { EngineError(.signing, .identity, "The signed app doesn't check out: \(why).") }
        try verifyClaims(app: app, parts: parts, profiles: profiles)
        for path in report.parts.map(\.path) {
            let folder = path.isEmpty ? app : app.appendingPathComponent(path)
            let name = path.isEmpty ? "the app" : path
            guard let info = try? PropertyListSerialization.propertyList(from: Data(contentsOf: folder.appendingPathComponent("Info.plist")), format: nil) as? [String: Any],
                  let executable = info["CFBundleExecutable"] as? String,
                  let program = try? Data(contentsOf: folder.appendingPathComponent(executable)),
                  let signature = try? CodeSignature(slice: program) else { throw fail("\(name) isn't signed") }
            let findings = signature.check(slice: program, infoPlist: try? Data(contentsOf: folder.appendingPathComponent("Info.plist")),
                                           codeResources: try? Data(contentsOf: folder.appendingPathComponent("_CodeSignature/CodeResources")))
            guard findings.ok else { throw fail("\(name): \(findings.problems.joined(separator: "; "))") }
            // The files on disk are still the ones sealed: the seal rebuilt from them is byte for byte the signed one.
            guard let sealed = try? Data(contentsOf: folder.appendingPathComponent("_CodeSignature/CodeResources")),
                  (try? ResourceSeal.build(bundle: folder, executable: executable)) == sealed else {
                throw fail("\(name)'s files aren't the ones it sealed")
            }
            guard let cms = signature.blobs[0x10000], cms.range(of: certificate) != nil else { throw fail("\(name) isn't signed with the signing certificate") }
            // The CMS signature itself, over the CodeDirectory, by exactly the signing certificate (trust isn't
            // evaluated here; installation does that).
            #if os(macOS)
            guard Self.cmsVerifies(cms, content: signature.directories[0].blob) else { throw fail("\(name)'s CMS signature doesn't verify") }
            #endif
            guard Self.signatureVerifies(cms, content: signature.directories[0].blob, certificate: certificate) else {
                throw fail("\(name)'s CMS signature doesn't verify")
            }
        }
    }

    /// The code signature's CMS blob (after its 8-byte blob header): one signer, `certificate`, whose signature over
    /// the signed attributes verifies and whose signed digest is the content's. Works on iOS and the Mac alike.
    public static func signatureVerifies(_ cms: Data, content: Data, certificate: Data) -> Bool {
        guard cms.count > 8, let opened = try? ProfileEnvelope.verifiedContent(Data(cms.dropFirst(8)), detached: content) else { return false }
        return opened.signer == certificate
    }

    #if os(macOS)
    static func cmsVerifies(_ cms: Data, content: Data) -> Bool {
        var decoder: CMSDecoder?
        guard CMSDecoderCreate(&decoder) == errSecSuccess, let decoder, cms.count > 8 else { return false }
        let body = cms.dropFirst(8)
        guard body.withUnsafeBytes({ CMSDecoderUpdateMessage(decoder, $0.baseAddress!, body.count) }) == errSecSuccess,
              CMSDecoderSetDetachedContent(decoder, content as CFData) == errSecSuccess,
              CMSDecoderFinalizeMessage(decoder) == errSecSuccess else { return false }
        var status = CMSSignerStatus.unsigned
        return CMSDecoderCopySignerStatus(decoder, 0, SecPolicyCreateBasicX509(), false, &status, nil, nil) == errSecSuccess && status == .valid
    }
    #endif

    /// The plan's claims on the signed app: each part's identifier, its own profile, and exactly the profile's
    /// entitlements in its signature.
    func verifyClaims(app: URL, parts: [PlannedPart], profiles: [String: Profile]) throws {
        func fail(_ why: String) -> EngineError { EngineError(.signing, .identity, "The signed app doesn't check out: \(why).") }
        for part in parts {
            let folder = part.path.isEmpty ? app : app.appendingPathComponent(part.path)
            let name = part.path.isEmpty ? "the app" : part.path
            guard let profile = profiles[part.installedIdentifier],
                  (try? Data(contentsOf: folder.appendingPathComponent("embedded.mobileprovision"))) == profile.data else {
                throw fail("\(name) doesn't carry its profile")
            }
            let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: folder.appendingPathComponent("Info.plist")),
                                                                  format: nil) as? [String: Any]
            guard info?["CFBundleIdentifier"] as? String == part.installedIdentifier,
                  let executable = info?["CFBundleExecutable"] as? String else { throw fail("\(name) has the wrong identifier") }
            guard let signed = try ContainerEngine.signedEntitlements(of: folder.appendingPathComponent(executable)) else {
                throw fail("\(name) has no entitlements in its signature")
            }
            let expected = try profile.entitlements(for: part.installedIdentifier)
            guard (try? signed.mapValues { try PlistValue($0) }) == expected else { throw fail("\(name)'s entitlements aren't the profile's") }
        }
    }

    #if os(macOS)
    /// Packs the signed app's Payload folder as a package (Mac: zip, which, writing to a file, puts every size in
    /// its local header: Continuum's reader refuses data descriptors, which ditto writes), reads it back with
    /// Continuum's own reader, and returns it with its digest.
    public func pack(_ prepared: PreparedBundle, parts: [PlannedPart], into package: URL, tool: Tool = SystemTool()) throws -> SignedPackage {
        let payload = prepared.app.deletingLastPathComponent()
        guard payload.lastPathComponent == "Payload", !FileManager.default.fileExists(atPath: package.path) else {
            throw EngineError(.signing, .identity, "The signed app isn't in a Payload folder, or the package already exists.")
        }
        let packed = try tool.run("/bin/sh", ["-c", "cd \"$1\" && exec /usr/bin/zip -q -r -X \"$2\" Payload", "pack",
                                              payload.deletingLastPathComponent().path, package.path])
        guard packed.status == 0 else { throw EngineError(.signing, .identity, "The signed app couldn't be packed.") }
        let report = try ContainerEngine().inspect(package)
        let planned = parts.map(\.installedIdentifier)
        guard report.parts.filter({ $0.kind != .framework }).map(\.identifier) == planned, report.parts.allSatisfy(\.signed) else {
            throw EngineError(.signing, .identity, "The packed app doesn't read back as the signed app.")
        }
        return SignedPackage(package: package, digest: report.digest, parts: parts)
    }
    #endif
}
