// The writing half of Continuum's code signatures: the DER entitlements blob and the CodeDirectory, built from a
// program and its bundle. Each is the exact inverse of what CodeSignature reads, and is checked byte for byte against
// signatures Apple's tools wrote. Nothing here holds a key: the CMS signature over the CodeDirectory is separate.
// Foundation and CryptoKit only, so it runs on iOS.

import Foundation

public enum SignatureWriter {
    public struct Problem: Error, Equatable, Sendable { public let reason: String }

    // MARK: Blobs

    public static let requirementsMagic: UInt32 = 0xFADE_0C01
    public static let entitlementsMagic: UInt32 = 0xFADE_7171
    public static let derEntitlementsMagic: UInt32 = 0xFADE_7172

    /// A blob: magic, total length, payload.
    public static func blob(_ magic: UInt32, _ payload: Data) -> Data { be(magic) + be(UInt32(8 + payload.count)) + payload }

    /// An empty requirement set (no designated requirement).
    public static let emptyRequirements = be(requirementsMagic) + be(12) + be(0)

    // MARK: DER entitlements

    /// The DER form iOS checks alongside the XML entitlements: [APPLICATION 16] { INTEGER 1, [CONTEXT 16] dictionary },
    /// a dictionary being its entries as SEQUENCE { UTF8String key, value } in key order.
    public static func derEntitlements(_ plist: Data) throws -> Data {
        guard let root = (try? PropertyListSerialization.propertyList(from: plist, format: nil)) as? [String: Any] else {
            throw Problem(reason: "the entitlements aren't a dictionary")
        }
        return der(0x70, der(0x02, Data([1])) + (try dictionary(root)))
    }

    static func dictionary(_ value: [String: Any]) throws -> Data {
        var body = Data()
        for key in value.keys.sorted(by: { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }) {
            body += der(0x30, der(0x0C, Data(key.utf8)) + (try element(value[key]!)))
        }
        return der(0xB0, body)
    }

    static func element(_ value: Any) throws -> Data {
        switch value {
        case let text as String: return der(0x0C, Data(text.utf8))
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): return der(0x01, Data([number.boolValue ? 0xFF : 0]))
        case let number as NSNumber:
            var bytes = withUnsafeBytes(of: number.int64Value.bigEndian, Array.init)
            while bytes.count > 1, (bytes[0] == 0 && bytes[1] & 0x80 == 0) || (bytes[0] == 0xFF && bytes[1] & 0x80 != 0) { bytes.removeFirst() }
            return der(0x02, Data(bytes))
        case let array as [Any]: return der(0x30, try array.reduce(Data()) { $0 + (try element($1)) })
        case let dictionary as [String: Any]: return try Self.dictionary(dictionary)
        default: throw Problem(reason: "an entitlement has a value DER entitlements can't hold")
        }
    }

    static func der(_ tag: UInt8, _ content: Data) -> Data {
        var length = Data()
        if content.count < 0x80 { length.append(UInt8(content.count)) } else {
            var bytes = withUnsafeBytes(of: UInt64(content.count).bigEndian, Array.init)
            while bytes.first == 0 { bytes.removeFirst() }
            length.append(0x80 | UInt8(bytes.count))
            length.append(contentsOf: bytes)
        }
        return Data([tag]) + length + content
    }

    // MARK: CodeDirectory

    public struct DirectoryInput: Sendable {
        public var identifier: String
        public var teamIdentifier: String?
        public var flags: UInt32 = 0
        public var hashType: CodeSignature.HashType = .sha256
        public var pageSize = 4096
        /// Bytes of the program the code hashes cover: everything before the signature.
        public var codeLimit: Int
        /// Hashes of special slots 1...7 that exist (1 Info.plist, 2 requirements, 3 CodeResources, 5 entitlements,
        /// 7 DER entitlements); missing slots below the highest are zero.
        public var specialHashes: [Int: Data] = [:]
        public var platform: UInt8 = 0
        public var execSegmentBase: UInt64 = 0
        public var execSegmentLimit: UInt64 = 0
        public var execSegmentFlags: UInt64 = 0

        public init(identifier: String, teamIdentifier: String?, codeLimit: Int) {
            self.identifier = identifier
            self.teamIdentifier = teamIdentifier
            self.codeLimit = codeLimit
        }
    }

    /// A version 0x20400 CodeDirectory for `program` (its first `codeLimit` bytes are hashed page by page).
    public static func codeDirectory(_ input: DirectoryInput, program: Data) throws -> Data {
        guard input.codeLimit <= program.count, input.codeLimit > 0, input.pageSize > 0, input.pageSize & (input.pageSize - 1) == 0,
              !input.identifier.isEmpty, !input.identifier.utf8.contains(0), !(input.teamIdentifier?.utf8.contains(0) ?? false) else {
            throw Problem(reason: "the CodeDirectory input is invalid")
        }
        let hashSize = input.hashType == .sha1 ? 20 : 32
        let special = input.specialHashes.keys.max() ?? 0
        guard input.specialHashes.keys.allSatisfy({ $0 >= 1 }), input.specialHashes.values.allSatisfy({ $0.count == hashSize }) else {
            throw Problem(reason: "a special slot hash is the wrong size")
        }
        let header = 88
        let identifier = Data(input.identifier.utf8) + Data([0])
        let team = input.teamIdentifier.map { Data($0.utf8) + Data([0]) } ?? Data()
        let identOffset = header, teamOffset = input.teamIdentifier == nil ? 0 : header + identifier.count
        let hashOffset = header + identifier.count + team.count + special * hashSize
        let slots = (input.codeLimit + input.pageSize - 1) / input.pageSize
        let length = hashOffset + slots * hashSize
        var d = be(CodeSignature.directoryMagic) + be(UInt32(length)) + be(0x20400) + be(input.flags)
        d += be(UInt32(hashOffset)) + be(UInt32(identOffset)) + be(UInt32(special)) + be(UInt32(slots))
        d += be(UInt32(input.codeLimit > Int(UInt32.max) ? 0 : input.codeLimit))
        d += Data([UInt8(hashSize), input.hashType.rawValue, input.platform, UInt8(input.pageSize.trailingZeroBitCount)])
        d += be(0) + be(0) + be(UInt32(teamOffset)) + be(0)                     // spare2, scatterOffset, teamOffset, spare3
        d += be64(input.codeLimit > Int(UInt32.max) ? UInt64(input.codeLimit) : 0)
        d += be64(input.execSegmentBase) + be64(input.execSegmentLimit) + be64(input.execSegmentFlags)
        d += identifier + team
        for slot in stride(from: special, through: 1, by: -1) { d += input.specialHashes[slot] ?? Data(count: hashSize) }
        for page in 0..<slots {
            let start = page * input.pageSize, end = min(start + input.pageSize, input.codeLimit)
            d += CodeSignature.hash(program.subdata(in: start..<end), input.hashType)
        }
        return d
    }

    static func be(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
    static func be64(_ v: UInt64) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
}
