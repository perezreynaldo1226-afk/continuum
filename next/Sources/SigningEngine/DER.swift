// A minimal, strict DER reader: enough to open a provisioning profile's CMS envelope and to read a certificate's
// validity and subject on platforms without the Mac's CMS and certificate APIs. Definite lengths only; anything
// malformed, truncated or ambiguous is refused rather than guessed.

import Foundation

struct DER: Equatable {
    struct Problem: Error, Equatable { let reason: String }

    /// The identifier octet (class, constructed bit and tag number; only single-octet tags are accepted).
    let tag: UInt8
    /// The whole element, header included, as it appears in the input.
    let encoded: Data
    /// The content octets.
    let content: Data

    static let sequence: UInt8 = 0x30, set: UInt8 = 0x31, integer: UInt8 = 0x02, octetString: UInt8 = 0x04
    static let oid: UInt8 = 0x06, null: UInt8 = 0x05, utcTime: UInt8 = 0x17, generalizedTime: UInt8 = 0x18
    static func context(_ number: UInt8, constructed: Bool = true) -> UInt8 { 0x80 | (constructed ? 0x20 : 0) | number }

    var isConstructed: Bool { tag & 0x20 != 0 }

    /// Reads exactly one element filling all of `data`.
    static func parse(_ data: Data) throws -> DER {
        let bytes = Data(data)
        let (element, end) = try read(bytes, at: 0)
        guard end == bytes.count else { throw Problem(reason: "trailing bytes after the element") }
        return element
    }

    /// The elements inside a constructed element, in order.
    func children() throws -> [DER] {
        guard isConstructed else { throw Problem(reason: "a primitive element has no children") }
        var out: [DER] = []
        var offset = 0
        while offset < content.count {
            let (element, end) = try Self.read(content, at: offset)
            out.append(element)
            offset = end
        }
        return out
    }

    /// The children, requiring this element's tag and at least `minimum` of them.
    func children(of expected: UInt8, minimum: Int = 0) throws -> [DER] {
        guard tag == expected else { throw Problem(reason: String(format: "expected tag %02x, found %02x", expected, tag)) }
        let list = try children()
        guard list.count >= minimum else { throw Problem(reason: "too few elements") }
        return list
    }

    /// An object identifier in dotted form.
    func objectIdentifier() throws -> String {
        guard tag == Self.oid, let first = content.first, content.last.map({ $0 & 0x80 == 0 }) == true else {
            throw Problem(reason: "not an object identifier")
        }
        var parts = [first < 80 ? UInt64(first / 40) : 2, first < 80 ? UInt64(first % 40) : UInt64(first) - 80]
        var value: UInt64 = 0
        for byte in content.dropFirst() {
            guard value < (1 << 56) else { throw Problem(reason: "object identifier arc too large") }
            value = (value << 7) | UInt64(byte & 0x7f)
            if byte & 0x80 == 0 { parts.append(value); value = 0 }
        }
        return parts.map(String.init).joined(separator: ".")
    }

    /// A UTCTime or GeneralizedTime in the strict DER form (UTC, "Z", seconds present).
    func time() throws -> Date {
        guard let text = String(data: content, encoding: .ascii), text.hasSuffix("Z") else { throw Problem(reason: "not a time") }
        let digits = String(text.dropLast())
        guard digits.allSatisfy(\.isNumber) else { throw Problem(reason: "not a time") }
        var full: String
        switch (tag, digits.count) {
        case (Self.utcTime, 12):
            let year = Int(digits.prefix(2))!
            full = (year >= 50 ? "19" : "20") + digits
        case (Self.generalizedTime, 14):
            full = digits
        default:
            throw Problem(reason: "not a DER time")
        }
        var components = DateComponents()
        let n = full.map { Int(String($0))! }
        func number(_ range: Range<Int>) -> Int { range.reduce(0) { $0 * 10 + n[$1] } }
        components.year = number(0..<4); components.month = number(4..<6); components.day = number(6..<8)
        components.hour = number(8..<10); components.minute = number(10..<12); components.second = number(12..<14)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        guard components.month! >= 1, components.month! <= 12, let date = calendar.date(from: components),
              calendar.dateComponents(in: calendar.timeZone, from: date).day == components.day else {
            throw Problem(reason: "an impossible date")
        }
        return date
    }

    private static func read(_ data: Data, at start: Int) throws -> (DER, Int) {
        let base = data.startIndex
        func byte(_ i: Int) throws -> UInt8 {
            guard i < data.count else { throw Problem(reason: "truncated") }
            return data[base + i]
        }
        let tag = try byte(start)
        guard tag & 0x1f != 0x1f else { throw Problem(reason: "multi-octet tags aren't supported") }
        let first = try byte(start + 1)
        var length = 0
        var header = 2
        if first & 0x80 == 0 {
            length = Int(first)
        } else {
            let count = Int(first & 0x7f)
            guard count >= 1, count <= 4 else { throw Problem(reason: count == 0 ? "indefinite lengths aren't DER" : "length too long") }
            for i in 0..<count { length = (length << 8) | Int(try byte(start + 2 + i)) }
            guard length >= 0x80, try byte(start + 2) != 0 else { throw Problem(reason: "a length that isn't minimal") }
            header += count
        }
        let end = start + header + length
        guard end <= data.count, end >= start + header else { throw Problem(reason: "truncated") }
        let element = DER(tag: tag, encoded: data.subdata(in: (base + start)..<(base + end)),
                          content: data.subdata(in: (base + start + header)..<(base + end)))
        return (element, end)
    }
}

/// The few certificate fields Continuum needs, read from the DER itself so iOS and macOS agree.
struct CertificateFields: Equatable {
    let serial: Data
    let notBefore: Date
    let notAfter: Date
    /// Subject attributes by OID (commonName 2.5.4.3, organizationalUnitName 2.5.4.11, …), first value of each.
    let subject: [String: String]
    let issuerAndSerial: Data
    let issuer: Data

    var commonName: String? { subject["2.5.4.3"] }
    var organizationalUnit: String? { subject["2.5.4.11"] }

    init(_ der: Data) throws {
        let certificate = try DER.parse(der).children(of: DER.sequence, minimum: 3)
        var tbs = try certificate[0].children(of: DER.sequence, minimum: 6)
        if tbs[0].tag == DER.context(0) { tbs.removeFirst() }
        guard tbs.count >= 6, tbs[0].tag == DER.integer else { throw DER.Problem(reason: "not a certificate") }
        serial = tbs[0].content
        issuer = tbs[2].encoded
        let validity = try tbs[3].children(of: DER.sequence, minimum: 2)
        notBefore = try validity[0].time()
        notAfter = try validity[1].time()
        var names: [String: String] = [:]
        for rdn in try tbs[4].children(of: DER.sequence) {
            for attribute in try rdn.children(of: DER.set) {
                let pair = try attribute.children(of: DER.sequence, minimum: 2)
                let key = try pair[0].objectIdentifier()
                if names[key] == nil, let value = String(data: pair[1].content, encoding: .utf8) { names[key] = value }
            }
        }
        subject = names
        issuerAndSerial = tbs[2].encoded + tbs[0].encoded
    }
}
