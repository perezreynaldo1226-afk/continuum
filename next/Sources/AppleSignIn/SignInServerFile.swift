// The sign-in server file the Mac makes for this iPhone (the same schema-1 device file the current Continuum
// imports): the server's https address, its certificate authority pinned by fingerprint, and this iPhone's own
// certificate and P-256 key, which the server's front door requires. Checked whole before anything is saved.

import CryptoKit
import Foundation
import Security

public struct SignInServerFile: Equatable, Sendable {
    public let origin: URL
    public let authority: Data          // DER
    public let authoritySHA256: String
    public let deviceCertificate: Data  // DER
    let deviceKey: Data                 // X9.63: 04 || X || Y || D

    public enum Problem: Error, Equatable, Sendable {
        case notTheFile, origin, authority, certificate, key, mismatch
        public var words: String {
            switch self {
            case .notTheFile: return "This isn't a Continuum sign-in server file."
            case .origin: return "The file's server address isn't an https address with a port."
            case .authority: return "The file's server authority doesn't match its fingerprint."
            case .certificate: return "The file's iPhone certificate can't be read."
            case .key: return "The file's iPhone key can't be read."
            case .mismatch: return "The file's iPhone key doesn't belong to its certificate."
            }
        }
    }

    public static func read(_ data: Data) throws -> SignInServerFile {
        guard data.count <= 64 * 1024, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], json["schema"] as? Int == 1,
              let originText = json["origin"] as? String, let ca = json["ca"] as? String, let pinned = json["ca_sha256"] as? String,
              let device = json["device"] as? String, let keyText = json["device_key"] as? String else { throw Problem.notTheFile }
        guard let origin = origin(originText) else { throw Problem.origin }
        let digest = SHA256.hash(data: Data(ca.utf8)).map { String(format: "%02x", $0) }.joined()
        guard digest == pinned.lowercased(), let caDER = pem(ca, "CERTIFICATE"), SecCertificateCreateWithData(nil, caDER as CFData) != nil else {
            throw Problem.authority
        }
        guard let certificateDER = pem(device, "CERTIFICATE"), let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData) else {
            throw Problem.certificate
        }
        let raw = pem(keyText, "EC PRIVATE KEY").flatMap(ecKey(sec1:)) ?? pem(keyText, "PRIVATE KEY").flatMap(ecKey(pkcs8:))
        guard let raw else { throw Problem.key }
        guard let publicKey = SecCertificateCopyKey(certificate), let publicBytes = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
            throw Problem.certificate
        }
        guard publicBytes == raw.prefix(65) else { throw Problem.mismatch }
        return SignInServerFile(origin: origin, authority: caDER, authoritySHA256: digest, deviceCertificate: certificateDER, deviceKey: raw)
    }

    static func origin(_ text: String) -> URL? {
        guard let c = URLComponents(string: text), c.scheme == "https", let host = c.host, !host.isEmpty, c.port != nil,
              c.path.isEmpty || c.path == "/", c.query == nil, c.user == nil, c.password == nil, c.fragment == nil else { return nil }
        var clean = c; clean.path = ""
        return clean.url
    }

    static func pem(_ text: String, _ label: String) -> Data? {
        guard let start = text.range(of: "-----BEGIN \(label)-----"),
              let end = text.range(of: "-----END \(label)-----", range: start.upperBound..<text.endIndex) else { return nil }
        return Data(base64Encoded: String(text[start.upperBound..<end.lowerBound].filter { !$0.isWhitespace }))
    }

    static func element(_ data: Data) -> (tag: UInt8, body: Data, rest: Data)? {
        let b = [UInt8](data)
        guard b.count >= 2 else { return nil }
        var length = Int(b[1]), offset = 2
        if length & 0x80 != 0 {
            let n = length & 0x7f
            guard (1...2).contains(n), b.count >= 2 + n else { return nil }
            length = b[2..<(2 + n)].reduce(0) { $0 << 8 | Int($1) }
            offset = 2 + n
        }
        guard b.count >= offset + length else { return nil }
        return (b[0], Data(b[offset..<(offset + length)]), Data(b[(offset + length)...]))
    }

    /// SEC1: SEQUENCE { 1, OCTET STRING d, [0] curve, [1] BIT STRING public }.
    static func ecKey(sec1: Data) -> Data? {
        guard let seq = element(sec1), seq.tag == 0x30, let version = element(seq.body), version.tag == 0x02, version.body == Data([1]),
              let secret = element(version.rest), secret.tag == 0x04, secret.body.count == 32 else { return nil }
        var rest = secret.rest, publicKey: Data?
        while let next = element(rest) {
            if next.tag == 0xa1, let bits = element(next.body), bits.tag == 0x03, bits.body.count == 66, bits.body.first == 0 { publicKey = bits.body.dropFirst() }
            rest = next.rest
        }
        guard let publicKey, publicKey.first == 0x04 else { return nil }
        return publicKey + secret.body
    }

    /// PKCS #8: SEQUENCE { 0, SEQUENCE { ecPublicKey, prime256v1 }, OCTET STRING SEC1 }.
    static func ecKey(pkcs8: Data) -> Data? {
        let prime256v1 = Data([0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07])
        guard let seq = element(pkcs8), seq.tag == 0x30, let version = element(seq.body), version.tag == 0x02,
              let algorithm = element(version.rest), algorithm.tag == 0x30, algorithm.body.range(of: prime256v1) != nil,
              let wrapped = element(algorithm.rest), wrapped.tag == 0x04 else { return nil }
        return ecKey(sec1: wrapped.body)
    }

    /// The iPhone's private key as a key object (kept in memory; the file itself is kept in the keychain).
    func privateKey() throws -> SecKey {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate, kSecAttrKeySizeInBits: 256]
        guard let key = SecKeyCreateWithData(deviceKey as CFData, attributes as CFDictionary, nil) else { throw Problem.key }
        return key
    }
}
