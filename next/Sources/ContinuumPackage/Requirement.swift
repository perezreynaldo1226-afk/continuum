// Designated requirements in Apple's compiled form: what the system checks a later signature of the same app
// against. Only the two forms Continuum writes: an Apple-signed program's, and a developer-signed app's.
// Checked byte for byte against Apple's requirement compiler (csreq) and Apple's own signatures.

import Foundation

public enum Requirement {
    static let requirementMagic: UInt32 = 0xFADE_0C00
    static let opIdent: UInt32 = 2, opAppleAnchor: UInt32 = 3, opAnd: UInt32 = 6, opCertField: UInt32 = 11
    static let opCertGeneric: UInt32 = 14, opAppleGenericAnchor: UInt32 = 15
    static let matchExists: UInt32 = 0, matchEqual: UInt32 = 1
    /// Apple's WWDR intermediate marker: 1.2.840.113635.100.6.2.1.
    static let developerIntermediate = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x63, 0x64, 0x06, 0x02, 0x01])

    /// `identifier "<identifier>" and anchor apple generic and certificate leaf[subject.CN] = "<name>" and
    /// certificate 1[field.1.2.840.113635.100.6.2.1]` — the requirement of an app signed with a development certificate.
    public static func developer(identifier: String, certificateName: String) -> Data {
        requirement(and([ident(identifier), be(opAppleGenericAnchor),
                         be(opCertField) + be(0) + string("subject.CN") + be(matchEqual) + string(certificateName),
                         be(opCertGeneric) + be(1) + bytes(developerIntermediate) + be(matchExists)]))
    }

    /// `identifier "<identifier>" and anchor apple`.
    public static func apple(identifier: String) -> Data { requirement(and([ident(identifier), be(opAppleAnchor)])) }

    /// The requirement set of a signature holding only a designated requirement (slot type 3).
    public static func set(designated: Data) -> Data {
        be(SignatureWriter.requirementsMagic) + be(UInt32(20 + designated.count)) + be(1) + be(3) + be(20) + designated
    }

    static func requirement(_ expression: Data) -> Data { be(requirementMagic) + be(UInt32(12 + expression.count)) + be(1) + expression }
    /// `a and b and c` is and(and(a, b), c), as Apple's compiler writes it (zsign nests the other way; same meaning,
    /// different bytes).
    static func and(_ terms: [Data]) -> Data { terms.dropFirst().reduce(terms[0]) { be(opAnd) + $0 + $1 } }
    static func ident(_ text: String) -> Data { be(opIdent) + string(text) }
    static func string(_ text: String) -> Data { bytes(Data(text.utf8)) }
    static func bytes(_ data: Data) -> Data { be(UInt32(data.count)) + data + Data(count: (4 - data.count % 4) % 4) }
    static func be(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
}
