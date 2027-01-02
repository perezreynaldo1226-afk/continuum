// The keys of an Apple Account sign-in: stretching the password, opening the session data Apple returns after
// the password proof, and opening the developer-services token. Continuum's own code; the formats are Apple's.

import CommonCrypto
import CryptoKit
import Foundation

/// The password, stretched the way Apple asks. Holds no copy of the password itself.
struct StretchedPassword: Equatable {
    let salt: [UInt8]
    let iterations: Int
    let method: String
    let value: [UInt8]

    /// Apple names the method: "s2k" stretches SHA-256(password), "s2k_fo" its lower-case hex. PBKDF2-HMAC-SHA256, 32 bytes.
    init(_ password: String, method: String, salt: [UInt8], iterations: Int) throws {
        guard method == "s2k" || method == "s2k_fo" else { throw SignInProblem.appleChanged("an unknown password method") }
        guard (1...10_000_000).contains(iterations), !salt.isEmpty else { throw SignInProblem.appleChanged("unusual password parameters") }
        let digest = Array(SHA256.hash(data: Data(password.utf8)))
        let input = method == "s2k" ? digest : Array(digest.map { String(format: "%02x", $0) }.joined().utf8)
        var out = [UInt8](repeating: 0, count: 32)
        let status = input.withUnsafeBytes { raw in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), raw.baseAddress!.assumingMemoryBound(to: Int8.self), input.count,
                                 salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations), &out, out.count)
        }
        guard status == kCCSuccess else { throw SignInProblem.appleChanged("a password that couldn't be stretched") }
        self.salt = salt; self.iterations = iterations; self.method = method; self.value = out
    }

    /// Whether Apple's new parameters are the ones this was made with (the second proof, after the code).
    func fits(method: String, salt: [UInt8], iterations: Int) -> Bool {
        self.method == method && self.salt == salt && self.iterations == iterations
    }
}

enum AppleKeys {
    static func mac(_ key: [UInt8], _ parts: [UInt8]...) -> [UInt8] {
        var h = HMAC<SHA256>(key: SymmetricKey(data: key))
        for p in parts { h.update(data: p) }
        return Array(h.finalize())
    }

    static func decryptCBC(key: [UInt8], iv: [UInt8], _ sealed: [UInt8]) -> [UInt8]? {
        guard sealed.count >= 16, sealed.count % 16 == 0 else { return nil }
        var out = [UInt8](repeating: 0, count: sealed.count)
        var written = 0
        guard CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0, key, key.count, iv, sealed, sealed.count,
                      &out, out.count, &written) == kCCSuccess, written == sealed.count,
              let pad = out.last, (1...16).contains(pad), out.suffix(Int(pad)).allSatisfy({ $0 == pad }) else { return nil }
        return Array(out.prefix(written - Int(pad)))
    }

    /// The session data after the password proof, AES-CBC under HMAC-derived key and IV. Which SRP value the key is
    /// made from varies between Apple's clients, so both are tried: S itself, and H(S).
    static func sessionData(_ sealed: [UInt8], srp: SRPSession) -> [String: Any]? {
        for base in [srp.premaster, srp.key] {
            let key = mac(base, Array("extra data key:".utf8))
            let iv = Array(mac(base, Array("extra data iv:".utf8)).prefix(16))
            if let plain = decryptCBC(key: key, iv: iv, sealed), let found = AppleWire.dictionary(Data(plain)) { return found }
        }
        return nil
    }

    /// The developer-services token arrives as "XYZ", a 16-byte nonce, then AES-GCM ciphertext and tag under the
    /// session key, with "XYZ" authenticated.
    static func openToken(_ sealed: [UInt8], sessionKey: [UInt8]) -> [UInt8]? {
        let marker: [UInt8] = Array("XYZ".utf8)
        guard sealed.count > 3 + 16 + 16, Array(sealed.prefix(3)) == marker,
              let nonce = try? AES.GCM.Nonce(data: sealed[3..<19]) else { return nil }
        let rest = sealed[19...]
        guard let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: rest.dropLast(16), tag: rest.suffix(16)) else { return nil }
        return (try? AES.GCM.open(box, using: SymmetricKey(data: sessionKey), authenticating: marker)).map(Array.init)
    }
}
