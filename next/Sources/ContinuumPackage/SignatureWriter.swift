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

// MARK: SuperBlob and the program around it

extension SignatureWriter {
    /// A SuperBlob holding `blobs` in the order given: (slot type, blob).
    public static func superBlob(_ blobs: [(type: UInt32, blob: Data)]) -> Data {
        let header = 12 + blobs.count * 8
        var index = Data(), body = Data(), offset = header
        for (type, blob) in blobs {
            index += be(type) + be(UInt32(offset))
            body += blob
            offset += blob.count
        }
        return be(CodeSignature.superBlobMagic) + be(UInt32(offset)) + be(UInt32(blobs.count)) + index + body
    }

    /// A thin 64-bit program ready for a signature of `reserve` bytes: everything before its signature (the bytes the
    /// code hashes cover, `codeLimit` long), with LC_CODE_SIGNATURE and __LINKEDIT sized for it. A program that has
    /// no LC_CODE_SIGNATURE yet (iOS libraries, unsigned builds) gets one, if its header has the 16 bytes of room
    /// every linker leaves; its signature then starts at the file's end, rounded up to 16 bytes.
    public static func prepare(_ slice: Data, reserve: Int) throws -> Data {
        func fail(_ why: String) -> Problem { Problem(reason: "the program can't take a signature: \(why)") }
        guard slice.count >= 32, slice.u32(0) == 0xFEED_FACF, reserve > 0, reserve % 16 == 0 else { throw fail("not a 64-bit program") }
        let commands = Int(slice.u32(16)), size = Int(slice.u32(20))
        guard 32 + size <= slice.count else { throw fail("load commands") }
        var signature: Int?, linkedit: Int?
        var at = 32
        for _ in 0..<commands {
            guard at + 8 <= 32 + size else { throw fail("load commands") }
            let command = slice.u32(at), length = Int(slice.u32(at + 4))
            guard length >= 8, at + length <= 32 + size else { throw fail("load command size") }
            if command == 0x1D { signature = at }
            if command == 0x19, length >= 72, slice.subdata(in: (at + 8)..<(at + 24)) == Data("__LINKEDIT".utf8) + Data(count: 6) { linkedit = at }
            at += length
        }
        guard let linkedit else { throw fail("no __LINKEDIT") }
        let fileOffset = Int(u64(slice, linkedit + 40)), vmSize = u64(slice, linkedit + 32)
        guard fileOffset + Int(u64(slice, linkedit + 48)) == slice.count else { throw fail("__LINKEDIT doesn't end the file") }
        var out: Data
        let signatureAt: Int
        if let signature {
            let offset = Int(slice.u32(signature + 8)), existing = Int(slice.u32(signature + 12))
            guard offset % 16 == 0, offset + existing == slice.count, fileOffset <= offset else { throw fail("its signature isn't at the end") }
            out = Data(slice.prefix(offset))
            signatureAt = signature
        } else {
            // Room for one more load command: between the commands' end and the first section's contents.
            guard 32 + size + 16 <= firstSectionOffset(slice, commands: commands), slice.subdata(in: (32 + size)..<(32 + size + 16)) == Data(count: 16) else {
                throw fail("no room in its header for a signature command")
            }
            let offset = (slice.count + 15) & ~15
            out = Data(slice) + Data(count: offset - slice.count)
            out.replaceSubrange((32 + size)..<(32 + size + 16), with: le(0x1D) + le(16) + le(UInt32(offset)) + le(0))
            out.replaceSubrange(16..<24, with: le(UInt32(commands + 1)) + le(UInt32(size + 16)))
            signatureAt = 32 + size
        }
        let offset = out.count
        out.replaceSubrange((out.startIndex + signatureAt + 12)..<(out.startIndex + signatureAt + 16), with: le(UInt32(reserve)))
        let fileSize = UInt64(offset + reserve - fileOffset)
        // __LINKEDIT's memory size covers its file size, in whole 16 KiB pages, never shrinking below what it was.
        let pages = (fileSize + 0x3FFF) & ~UInt64(0x3FFF)
        out.replaceSubrange((out.startIndex + linkedit + 48)..<(out.startIndex + linkedit + 56), with: le64(fileSize))
        out.replaceSubrange((out.startIndex + linkedit + 32)..<(out.startIndex + linkedit + 40), with: le64(max(vmSize, pages)))
        return Data(out)
    }

    /// The signed program: `prepared` (from `prepare`), then the SuperBlob, then zeros up to `reserve`.
    public static func finish(_ prepared: Data, superBlob: Data, reserve: Int) throws -> Data {
        guard superBlob.count <= reserve else { throw Problem(reason: "the signature is \(superBlob.count) bytes, more than the \(reserve) reserved") }
        return prepared + superBlob + Data(count: reserve - superBlob.count)
    }

    /// The smallest nonzero file offset of any section: load commands must end before it.
    static func firstSectionOffset(_ slice: Data, commands: Int) -> Int {
        var lowest = slice.count, at = 32
        for _ in 0..<commands {
            let command = slice.u32(at), length = Int(slice.u32(at + 4))
            guard length >= 8, at + length <= slice.count else { break }
            if command == 0x19, length >= 72 {
                let sections = Int(slice.u32(at + 64))
                for i in 0..<sections where at + 72 + (i + 1) * 80 <= at + length {
                    let offset = Int(slice.u32(at + 72 + i * 80 + 48))
                    if offset > 0 { lowest = min(lowest, offset) }
                }
            }
            at += length
        }
        return lowest
    }

    static func u64(_ data: Data, _ at: Int) -> UInt64 { UInt64(data.u32(at)) | UInt64(data.u32(at + 4)) << 32 }
    static func le(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    static func le64(_ v: UInt64) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
}
