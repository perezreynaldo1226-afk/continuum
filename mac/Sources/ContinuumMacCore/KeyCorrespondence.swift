import Foundation
import Security

enum KeyCorrespondenceProblem: Error, Equatable, Sendable {
    case wrongCertificate, malformedCertificate, invalidPlan, randomUnavailable, unsupportedKey, signatureFailed, wrongPrivateKey
}

// This is proof of possession only, not Apple authority, validity, revocation,
// entitlement safety or permission to sign/install. No challenge/signature or
// private key is returned or persisted.
struct KeyCorrespondenceReport: Equatable, Sendable {
    let planDigest: String
    let certificateSHA256: String
    let privateKeyMatched = true
    let appleTrustEstablished = false
    let installEligible = false
}

// A caller must separately authorize use of a particular signing key. This
// internal qualification primitive does not look up keys, change a keychain,
// export a private key, interact with an account or dispatch any operation.
// Only ephemeral fixture keys call it today; a persistent key may prompt
// and must not be invoked from the app until a bounded selection flow exists.
enum KeyCorrespondence {
    static func prove(privateKey: SecKey, leafDER: Data, plan: InstallPlan) throws -> KeyCorrespondenceReport {
        guard !leafDER.isEmpty, leafDER.count <= 1024 * 1024,
              SigningIdentityMatcher.digest(leafDER) == plan.signerSHA256 else {
            throw KeyCorrespondenceProblem.wrongCertificate
        }
        guard let certificate = SecCertificateCreateWithData(nil, leafDER as CFData),
              let publicKey = SecCertificateCopyKey(certificate) else {
            throw KeyCorrespondenceProblem.malformedCertificate
        }
        let digest = plan.digest
        guard digest.utf8.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw KeyCorrespondenceProblem.invalidPlan
        }
        // Start with RSA SHA-256 only; no algorithm downgrade or fallback.
        let algorithm = SecKeyAlgorithm.rsaSignatureMessagePKCS1v15SHA256
        guard SecKeyIsAlgorithmSupported(privateKey, .sign, algorithm),
              SecKeyIsAlgorithmSupported(publicKey, .verify, algorithm) else {
            throw KeyCorrespondenceProblem.unsupportedKey
        }
        var nonce = Data(count: 32)
        let status = nonce.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> OSStatus in
            guard let address = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, buffer.count, address)
        }
        guard status == errSecSuccess else { throw KeyCorrespondenceProblem.randomUnavailable }
        var message = Data("Continuum disposable possession proof v1\n".utf8)
        message.append(Data(digest.utf8))
        message.append(nonce)
        guard let signature = SecKeyCreateSignature(privateKey, algorithm, message as CFData, nil) else {
            throw KeyCorrespondenceProblem.signatureFailed
        }
        guard SecKeyVerifySignature(publicKey, algorithm, message as CFData, signature, nil) else {
            throw KeyCorrespondenceProblem.wrongPrivateKey
        }
        return KeyCorrespondenceReport(planDigest: digest, certificateSHA256: plan.signerSHA256)
    }
}
