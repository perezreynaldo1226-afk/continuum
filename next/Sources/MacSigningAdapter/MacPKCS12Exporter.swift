#if os(macOS)
import ContinuumCore
import CryptoKit
import Foundation
import Security

/// Internal seam: only the coordinator can invoke the production exporter,
/// after an exact fixture/profile/recipient review and owner confirmation.
protocol MacPKCS12Exporting: Sendable {
    func export(certificate: Data, fingerprint: String, password: String) throws -> Data
}

struct SystemMacPKCS12Exporter: MacPKCS12Exporting {
    func export(certificate: Data, fingerprint: String, password: String) throws -> Data {
        guard Self.sha1(certificate) == fingerprint, password.utf8.count == 32,
              let expected = SecCertificateCreateWithData(nil, certificate as CFData) else { throw Self.refuse() }
        var name: CFString?
        guard SecCertificateCopyCommonName(expected, &name) == errSecSuccess,
              let name, (name as String).hasPrefix("Apple Development:") || (name as String).hasPrefix("iPhone Developer:") else {
            throw Self.refuse()
        }
        // Do not fetch trust data from the network. The selected certificate is
        // also required to be listed in the current verified fixture profile.
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(expected, SecPolicyCreateWithProperties(kSecPolicyAppleCodeSigning, nil), &trust) == errSecSuccess,
              let trust, SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else { throw Self.refuse() }
        let query: [CFString: Any] = [kSecClass: kSecClassIdentity,
            kSecMatchLimit: kSecMatchLimitAll, kSecReturnRef: true]
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess,
              let local = found as? [SecIdentity] else { throw Self.refuse() }
        let matches = local.filter { identity in
            var cert: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert else { return false }
            return SecCertificateCopyData(cert) as Data == certificate
        }
        guard matches.count == 1, let identity = matches.first else { throw Self.refuse() }
        var key: SecKey?
        guard SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key,
              let attributes = SecKeyCopyAttributes(key) as? [CFString: Any],
              attributes[kSecAttrKeyType] as? String == kSecAttrKeyTypeRSA as String else { throw Self.refuse() }
        // Export one SecIdentity directly, never plaintext key material or a
        // whole keychain. The Security framework may ask the owner for access.
        return try Self.encode(identity, password: password)
    }

    static func encode(_ identity: SecIdentity, password: String) throws -> Data {
        let passphrase = password as CFString
        var parameters = SecItemImportExportKeyParameters()
        parameters.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
        parameters.passphrase = Unmanaged.passUnretained(passphrase as CFTypeRef)
        var output: CFData?
        let status = withExtendedLifetime(passphrase) {
            SecItemExport(identity, .formatPKCS12, SecItemImportExportFlags(rawValue: 0), &parameters, &output)
        }
        guard status == errSecSuccess, let output, CFDataGetLength(output) > 0,
              CFDataGetLength(output) <= 256 * 1024 else { throw refuse() }
        // Do not re-import on macOS: SecPKCS12Import can modify the keychain.
        // The iOS receiver independently checks one RSA identity and exact cert.
        return output as Data
    }

    static func newCode() throws -> String {
        // 128 random bits; user enters 32 lowercase hex characters once.
        var bytes = [UInt8](repeating: 0, count: 16)
        let size = bytes.count
        let result = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, size, $0.baseAddress!) }
        guard result == errSecSuccess else { throw refuse() }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func sha1(_ data: Data) -> String {
        Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func refuse() -> EngineError {
        EngineError(.signing, .identity, "The selected local signing identity could not be exported. No replacement certificate will be created.")
    }
}
#endif
