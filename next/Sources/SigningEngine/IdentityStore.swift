// The app's own signing identity: a certificate and its private key, kept in the app's keychain so the app can sign
// on the device. It is stored "after first unlock, this device only" (the owner's choice, so renewal can sign
// while the phone is locked, once it has been unlocked since it started): never synced, never in a backup, never exported
// again. Nothing here prints, logs or returns key material; the key is used only through KeychainSigningKey.
//
// On the Mac it uses the data-protection keychain only, never the login keychain.

import ContinuumCore
import ContinuumPackage
import CryptoKit
import Foundation
import Security

public struct StoredIdentity: Equatable, Sendable {
    /// SHA-1 of the certificate, uppercase hex: the name `security find-identity` and KeychainSigningKey use.
    public let sha1: String
    public let commonName: String
    /// The team in the certificate's subject (its organizational unit).
    public let team: String
    public let notAfter: Date
}

public enum IdentityStore {
    /// Every item this store writes carries this label, so it lists and removes only its own.
    static let label = "Continuum signing identity"

    static func refuse(_ why: String) -> EngineError { EngineError(.signing, .identity, why) }

    private static let gate = NSLock()
    private static var hostedCodeLoaded = false

    /// Call before any hosted code is loaded into this process. From then on, for the rest of this launch, the store
    /// refuses to import, list or hand out the signing key: code that isn't Continuum's never gets it through here.
    /// Signing waits for a launch that runs no hosted app.
    public static func lockForHostedCode() {
        gate.lock(); hostedCodeLoaded = true; gate.unlock()
    }

    /// Whether this launch has loaded (or is about to load) hosted code.
    public static var isLockedForHostedCode: Bool {
        gate.lock(); defer { gate.unlock() }
        return hostedCodeLoaded
    }

    static func requireCleanLaunch() throws {
        guard !isLockedForHostedCode else { throw refuse("Signing is off while an app runs inside Continuum; it happens at the next normal launch.") }
    }

    /// Tests only: a new launch.
    static func resetForTests() { gate.lock(); hostedCodeLoaded = false; gate.unlock() }

    /// Reads a certificate's identity fields: it must be an unexpired Apple development certificate with a team.
    public static func describe(certificate der: Data, now: Date = Date()) throws -> StoredIdentity {
        let fields: CertificateFields
        do { fields = try CertificateFields(der) } catch { throw refuse("The certificate can't be read.") }
        guard let name = fields.commonName, name.hasPrefix("Apple Development:") || name.hasPrefix("iPhone Developer:") else {
            throw refuse("That isn't an Apple development certificate.")
        }
        guard let team = fields.organizationalUnit, SigningEngine.isTeam(team) else { throw refuse("The certificate has no team.") }
        guard fields.notBefore <= now, now < fields.notAfter else { throw refuse("The certificate isn't valid now.") }
        let sha1 = Insecure.SHA1.hash(data: der).map { String(format: "%02X", $0) }.joined()
        return StoredIdentity(sha1: sha1, commonName: name, team: team, notAfter: fields.notAfter)
    }

    /// Imports a PKCS#12 file holding exactly one identity, and stores it. The file and password are not kept.
    /// Refuses a file that isn't one valid development identity. Storing the same identity again is not an error.
    @discardableResult
    public static func importPKCS12(_ file: Data, password: String, now: Date = Date()) throws -> StoredIdentity {
        try requireCleanLaunch()
        var items: CFArray?
        let status = SecPKCS12Import(file as CFData, [kSecImportExportPassphrase: password] as CFDictionary, &items)
        switch status {
        case errSecSuccess: break
        case errSecAuthFailed, errSecPkcs12VerifyFailure: throw refuse("The code is wrong.")
        default: throw refuse("The certificate file can't be read (\(status)).")
        }
        let entries = (items as? [[CFString: Any]]) ?? []
        guard entries.count == 1, let value = entries[0][kSecImportItemIdentity] else {
            throw refuse("The certificate file must hold exactly one identity.")
        }
        let identity = value as! SecIdentity
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else {
            throw refuse("The identity has no certificate.")
        }
        let stored = try describe(certificate: SecCertificateCopyData(certificate) as Data, now: now)
        var key: SecKey?
        guard SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key,
              let attributes = SecKeyCopyAttributes(key) as? [CFString: Any],
              attributes[kSecAttrKeyType] as? String == kSecAttrKeyTypeRSA as String else {
            throw refuse("The identity's key isn't an RSA key.")
        }
        var add = base
        add[kSecValueRef] = identity
        add[kSecAttrLabel] = label
        add[kSecAttrAccessible] = protection
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess || added == errSecDuplicateItem else { throw refuse("The identity can't be stored (\(added)).") }
        guard try identities().contains(stored) else { throw refuse("The identity wasn't stored.") }
        return stored
    }

    /// How the identity is protected: usable after the phone's first unlock since it started, on this device only.
    static let protection = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    /// Identities stored by an older Continuum were usable only while unlocked: moves their key and certificate to
    /// `protection`. Returns how many items changed. Only at a launch that runs no hosted app.
    @discardableResult
    public static func upgradeProtection() throws -> Int {
        try requireCleanLaunch()
        var changed = 0
        for itemClass in [kSecClassKey, kSecClassCertificate] {
            var query = base
            query[kSecClass] = itemClass
            query[kSecAttrLabel] = label
            query[kSecMatchLimit] = kSecMatchLimitAll
            query[kSecReturnAttributes] = true
            var found: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess else { continue }
            let old = ((found as? [[CFString: Any]]) ?? []).filter { ($0[kSecAttrAccessible] as? String) != protection as String }
            guard !old.isEmpty else { continue }
            var match = base
            match[kSecClass] = itemClass
            match[kSecAttrLabel] = label
            let status = SecItemUpdate(match as CFDictionary, [kSecAttrAccessible: protection] as CFDictionary)
            guard status == errSecSuccess else { throw refuse("The identity's protection can't be updated (\(status)).") }
            changed += old.count
        }
        return changed
    }

    /// The identities this store holds, whose certificates read as development certificates.
    public static func identities(now: Date = Date()) throws -> [StoredIdentity] {
        try requireCleanLaunch()
        var query = base
        query[kSecClass] = kSecClassIdentity
        query[kSecAttrLabel] = label
        query[kSecMatchLimit] = kSecMatchLimitAll
        query[kSecReturnRef] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw refuse("The keychain can't be read (\(status)).") }
        var out: [StoredIdentity] = []
        for identity in (found as? [SecIdentity]) ?? [] {
            var certificate: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate,
                  let stored = try? describe(certificate: SecCertificateCopyData(certificate) as Data, now: now) else { continue }
            if !out.contains(stored) { out.append(stored) }
        }
        return out.sorted { $0.notAfter > $1.notAfter }
    }

    /// Removes one stored identity (certificate and key). Removing one that isn't there is not an error.
    public static func remove(sha1: String) throws {
        var query = base
        query[kSecClass] = kSecClassIdentity
        query[kSecAttrLabel] = label
        query[kSecMatchLimit] = kSecMatchLimitAll
        query[kSecReturnRef] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return }
        guard status == errSecSuccess else { throw refuse("The keychain can't be read (\(status)).") }
        for identity in (found as? [SecIdentity]) ?? [] {
            var certificate: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else { continue }
            let der = SecCertificateCopyData(certificate) as Data
            guard Insecure.SHA1.hash(data: der).map({ String(format: "%02X", $0) }).joined() == sha1.uppercased() else { continue }
            var delete = base
            delete[kSecValueRef] = identity
            let removed = SecItemDelete(delete as CFDictionary)
            guard removed == errSecSuccess || removed == errSecItemNotFound else { throw refuse("The identity can't be removed (\(removed)).") }
        }
    }

    /// The signer's key for a stored identity.
    public static func signingKey(sha1: String, now: Date = Date()) throws -> BundleSigner.Key {
        try requireCleanLaunch()
        guard let stored = try identities(now: now).first(where: { $0.sha1 == sha1.uppercased() }) else {
            throw refuse("No stored signing identity has that certificate.")
        }
        return try KeychainSigningKey.find(sha1: stored.sha1, team: stored.team, dataProtection: true)
    }

    private static var base: [CFString: Any] {
        var query: [CFString: Any] = [:]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain] = true
        #endif
        return query
    }
}
