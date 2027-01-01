// The CMS signature of a code signature: a detached SignedData over the first CodeDirectory, signed by the
// certificate's key with SHA-256 and RSA (PKCS #1 v1.5), carrying Apple's CodeDirectory-hash attributes. The key
// never enters this code: the caller's `sign` closure signs the attributes (on iOS and the Mac, with
// SecKeyCreateSignature on a keychain key), so the same writer works wherever the key lives.

import CryptoKit
import Foundation

public enum CMSSignature {
    public struct Problem: Error, Equatable, Sendable { public let reason: String }
    public static let blobMagic: UInt32 = 0xFADE_0B01

    /// `directories`: every CodeDirectory blob, the first being the one the CMS content is (slot 0).
    /// `certificates`: the signing certificate's DER first, then any intermediates to include.
    public static func build(directories: [Data], certificates: [Data], signingTime: Date,
                             sign: (Data) throws -> Data) throws -> Data {
        guard let first = directories.first, let leaf = certificates.first else { throw Problem(reason: "nothing to sign") }
        let (issuer, serial) = try issuerAndSerial(leaf)
        let sha256 = oid([2, 16, 840, 1, 101, 3, 4, 2, 1])
        let data = oid([1, 2, 840, 113549, 1, 7, 1])
        let hashes = directories.map { Data(SHA256.hash(data: $0)) }
        let cdhashes = try PropertyListSerialization.data(fromPropertyList: ["cdhashes": hashes.map { $0.prefix(20) }], format: .xml, options: 0)
        let attributes = [
            attribute([1, 2, 840, 113549, 1, 9, 3], data),                                   // contentType
            attribute([1, 2, 840, 113549, 1, 9, 5], utcTime(signingTime)),                   // signingTime
            attribute([1, 2, 840, 113549, 1, 9, 4], der(0x04, hashes[0])),                   // messageDigest
            attribute([1, 2, 840, 113635, 100, 9, 1], der(0x04, cdhashes)),                  // Apple: CodeDirectory hashes
            attribute([1, 2, 840, 113635, 100, 9, 2], hashes.map { der(0x30, sha256 + der(0x04, $0)) }.reduce(Data(), +)),
        ].sorted { Array($0).lexicographicallyPrecedes(Array($1)) }                          // DER SET order
        let signed = attributes.reduce(Data(), +)
        let signature = try sign(der(0x31, signed))
        let signerInfo = der(0x30, integer(1) + der(0x30, issuer + serial) + algorithm(sha256)
                             + der(0xA0, signed) + algorithm(oid([1, 2, 840, 113549, 1, 1, 1])) + der(0x04, signature))
        let signedData = der(0x30, integer(1) + der(0x31, algorithm(sha256)) + der(0x30, data)
                             + der(0xA0, certificates.reduce(Data(), +)) + der(0x31, signerInfo))
        let content = der(0x30, oid([1, 2, 840, 113549, 1, 7, 2]) + der(0xA0, signedData))
        return SignatureWriter.blob(blobMagic, content)
    }

    /// The CodeDirectory hash the system records for a signature: SHA-256 of the directory, first 20 bytes.
    public static func cdhash(_ directory: Data) -> Data { Data(SHA256.hash(data: directory).prefix(20)) }

    // MARK: DER

    static func der(_ tag: UInt8, _ content: Data) -> Data { SignatureWriter.der(tag, content) }
    static func integer(_ value: UInt8) -> Data { der(0x02, Data([value])) }
    static func algorithm(_ oid: Data) -> Data { der(0x30, oid + Data([0x05, 0x00])) }
    static func attribute(_ id: [UInt], _ value: Data) -> Data { der(0x30, oid(id) + der(0x31, value)) }

    static func oid(_ parts: [UInt]) -> Data {
        var body = Data([UInt8(parts[0] * 40 + parts[1])])
        for var part in parts.dropFirst(2) {
            var bytes = [UInt8(part & 0x7F)]
            part >>= 7
            while part > 0 { bytes.insert(UInt8(part & 0x7F) | 0x80, at: 0); part >>= 7 }
            body.append(contentsOf: bytes)
        }
        return der(0x06, body)
    }

    static func utcTime(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        return der(0x17, Data(formatter.string(from: date).utf8))
    }

    /// The issuer Name and serialNumber INTEGER of a certificate, as DER elements (tag and length included).
    static func issuerAndSerial(_ certificate: Data) throws -> (issuer: Data, serial: Data) {
        func fail() -> Problem { Problem(reason: "the certificate can't be read") }
        var reader = DERReader(Data(certificate))
        guard let outer = reader.next(), outer.tag == 0x30 else { throw fail() }
        var fields = DERReader(outer.content)
        guard let tbs = fields.next(), tbs.tag == 0x30 else { throw fail() }
        var parts = DERReader(tbs.content)
        var element = parts.next()
        if element?.tag == 0xA0 { element = parts.next() }                                    // version
        guard let serial = element, serial.tag == 0x02, let algorithm = parts.next(), algorithm.tag == 0x30,
              let issuer = parts.next(), issuer.tag == 0x30 else { throw fail() }
        return (issuer.whole, serial.whole)
    }

    struct DERReader {
        struct Element { let tag: UInt8; let content: Data; let whole: Data }
        let data: Data
        var at: Int
        init(_ data: Data) { self.data = Data(data); at = 0 }

        mutating func next() -> Element? {
            guard at + 2 <= data.count else { return nil }
            let start = at, tag = data[at]
            var length = Int(data[at + 1])
            at += 2
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard count >= 1, count <= 4, at + count <= data.count else { return nil }
                length = data[at..<(at + count)].reduce(0) { $0 << 8 | Int($1) }
                at += count
            }
            guard length <= data.count - at else { return nil }
            defer { at += length }
            return Element(tag: tag, content: data.subdata(in: at..<(at + length)), whole: data.subdata(in: start..<(at + length)))
        }
    }
}
