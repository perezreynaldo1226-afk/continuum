// Continuum's own reading of Apple code signatures: the embedded signature's blobs, the CodeDirectory, and every hash it
// records, recomputed from the program and its bundle. The signer writes exactly this structure; the reader is what
// proves it. Foundation and CryptoKit only, so it runs on iOS as well as the Mac.

import ContinuumCore
import CryptoKit
import Foundation

public struct CodeSignature: Sendable {
    public enum HashType: UInt8, Sendable { case sha1 = 1, sha256 = 2 }

    public struct Directory: Sendable {
        public let version: UInt32
        public let flags: UInt32
        public let identifier: String
        public let teamIdentifier: String?
        public let hashType: HashType
        public let pageSize: Int
        public let codeLimit: Int
        /// Code page hashes, in order.
        public let codeHashes: [Data]
        /// Special slot hashes by slot number (1 Info.plist, 2 requirements, 3 CodeResources, 5 entitlements, 7 DER entitlements).
        public let specialHashes: [Int: Data]
        public let execSegmentBase: UInt64?
        public let execSegmentLimit: UInt64?
        public let execSegmentFlags: UInt64?
        /// The directory blob as stored, for the CMS signature and for comparing writers.
        public let blob: Data
    }

    /// Blob type by slot in the SuperBlob index (0 CodeDirectory, 2 requirements, 5 entitlements, 7 DER entitlements,
    /// 0x1000+ alternate CodeDirectories, 0x10000 CMS signature).
    public let blobs: [UInt32: Data]
    public let directories: [Directory]

    public static let superBlobMagic: UInt32 = 0xFADE_0CC0
    public static let directoryMagic: UInt32 = 0xFADE_0C02

    static func fail(_ why: String) -> EngineError { EngineError(.signing, .invalidPackage, "The code signature can't be read: \(why).") }

    /// Reads the signature of one Mach-O slice (thin program data).
    public init(slice: Data) throws {
        guard let range = try Self.signatureRange(slice) else { throw Self.fail("the program isn't signed") }
        let blob = slice.subdata(in: range)
        guard blob.count >= 12, blob.b32(0) == Self.superBlobMagic, Int(blob.b32(4)) <= blob.count else { throw Self.fail("no SuperBlob") }
        let count = Int(blob.b32(8))
        guard count <= 64, 12 + count * 8 <= blob.count else { throw Self.fail("index") }
        var blobs: [UInt32: Data] = [:]
        for i in 0..<count {
            let type = blob.b32(12 + i * 8), offset = Int(blob.b32(16 + i * 8))
            guard offset + 8 <= blob.count else { throw Self.fail("blob offset") }
            let length = Int(blob.b32(offset + 4))
            guard length >= 8, offset + length <= blob.count, blobs.updateValue(blob.subdata(in: offset..<(offset + length)), forKey: type) == nil else {
                throw Self.fail("blob bounds")
            }
        }
        self.blobs = blobs
        directories = try blobs.keys.filter { $0 == 0 || (0x1000..<0x1005).contains($0) }.sorted().map { try Self.directory(blobs[$0]!) }
        guard !directories.isEmpty else { throw Self.fail("no CodeDirectory") }
    }

    static func directory(_ d: Data) throws -> Directory {
        guard d.count >= 44, d.b32(0) == directoryMagic else { throw fail("CodeDirectory magic") }
        let version = d.b32(8), flags = d.b32(12)
        let hashOffset = Int(d.b32(16)), identOffset = Int(d.b32(20))
        let special = Int(d.b32(24)), slots = Int(d.b32(28)), limit = Int(d.b32(32))
        let hashSize = Int(d[d.startIndex + 36]), type = d[d.startIndex + 37], pageShift = Int(d[d.startIndex + 39])
        guard let hashType = HashType(rawValue: type), hashSize == (hashType == .sha1 ? 20 : 32) else { throw fail("hash type \(type)") }
        guard hashOffset - special * hashSize >= 0, hashOffset + slots * hashSize <= d.count else { throw fail("hash bounds") }
        func cString(_ at: Int) throws -> String {
            guard at > 0, at < d.count, let end = d[(d.startIndex + at)...].firstIndex(of: 0),
                  let text = String(data: d[(d.startIndex + at)..<end], encoding: .utf8) else { throw fail("a name") }
            return text
        }
        var team: String?
        if version >= 0x20200, d.count >= 52, d.b32(48) != 0 { team = try cString(Int(d.b32(48))) }
        var execBase: UInt64?, execLimit: UInt64?, execFlags: UInt64?
        if version >= 0x20400, d.count >= 88 {
            func u64(_ at: Int) -> UInt64 { UInt64(d.b32(at)) << 32 | UInt64(d.b32(at + 4)) }
            execBase = u64(64); execLimit = u64(72); execFlags = u64(80)
        }
        var specialHashes: [Int: Data] = [:]
        for slot in 1...max(special, 1) where slot <= special {
            let at = hashOffset - slot * hashSize
            specialHashes[slot] = d.subdata(in: (d.startIndex + at)..<(d.startIndex + at + hashSize))
        }
        let codeHashes = (0..<slots).map { i in d.subdata(in: (d.startIndex + hashOffset + i * hashSize)..<(d.startIndex + hashOffset + (i + 1) * hashSize)) }
        return Directory(version: version, flags: flags, identifier: try cString(identOffset), teamIdentifier: team, hashType: hashType,
                         pageSize: pageShift == 0 ? 0 : 1 << pageShift, codeLimit: limit, codeHashes: codeHashes, specialHashes: specialHashes,
                         execSegmentBase: execBase, execSegmentLimit: execLimit, execSegmentFlags: execFlags, blob: d)
    }

    /// The bytes of LC_CODE_SIGNATURE in a thin slice, or nil when it has none.
    static func signatureRange(_ slice: Data) throws -> Range<Int>? {
        guard slice.count >= 32, slice.u32(0) == 0xFEED_FACF else { throw fail("not a 64-bit program") }
        let commands = Int(slice.u32(16))
        var at = 32
        for _ in 0..<commands {
            guard at + 8 <= slice.count else { throw fail("load commands") }
            let command = slice.u32(at), size = Int(slice.u32(at + 4))
            guard size >= 8 else { throw fail("load command size") }
            if command == 0x1D {
                let offset = Int(slice.u32(at + 8)), length = Int(slice.u32(at + 12))
                guard offset + length <= slice.count else { throw fail("signature bounds") }
                return offset..<(offset + length)
            }
            at += size
        }
        return nil
    }

    // MARK: Checking

    /// What a check found wrong; empty means every recorded hash matches.
    public struct Findings: Equatable, Sendable {
        /// The program itself: page hashes and the signature's own blobs.
        public var code: [String] = []
        /// The bundle around it: Info.plist and CodeResources seals.
        public var seals: [String] = []
        public var problems: [String] { code + seals }
        public var ok: Bool { problems.isEmpty }
    }

    public static func hash(_ data: Data, _ type: HashType) -> Data {
        switch type {
        case .sha1: return Data(Insecure.SHA1.hash(data: data))
        case .sha256: return Data(SHA256.hash(data: data))
        }
    }

    /// Recomputes every hash each CodeDirectory records. `infoPlist` and `codeResources` are the bundle's files when
    /// the program is a bundle's main executable.
    public func check(slice: Data, infoPlist: Data?, codeResources: Data?) -> Findings {
        var findings = Findings()
        for directory in directories {
            let name = "\(directory.hashType) directory"
            // Code pages: every page up to codeLimit, the last one short.
            guard directory.codeLimit <= slice.count, directory.pageSize > 0 else { findings.code.append("\(name): code limit"); continue }
            let expectedSlots = (directory.codeLimit + directory.pageSize - 1) / directory.pageSize
            if directory.codeHashes.count != expectedSlots { findings.code.append("\(name): \(directory.codeHashes.count) page hashes for \(expectedSlots) pages") }
            for (i, recorded) in directory.codeHashes.enumerated() {
                let start = i * directory.pageSize, end = min(start + directory.pageSize, directory.codeLimit)
                guard start < end else { break }
                if Self.hash(slice.subdata(in: start..<end), directory.hashType) != recorded {
                    findings.code.append("\(name): page \(i) changed")
                    break
                }
            }
            func special(_ slot: Int, _ data: Data?, _ what: String) {
                let bundle = slot == 1 || slot == 3
                func note(_ text: String) { if bundle { findings.seals.append(text) } else { findings.code.append(text) } }
                guard let recorded = directory.specialHashes[slot], recorded.contains(where: { $0 != 0 }) else {
                    if data != nil, bundle { note("\(name): \(what) isn't sealed") }
                    return
                }
                guard let data else { note("\(name): \(what) is sealed but missing"); return }
                if Self.hash(data, directory.hashType) != recorded { note("\(name): \(what) changed") }
            }
            special(1, infoPlist, "Info.plist")
            special(2, blobs[2], "requirements")
            special(3, codeResources, "CodeResources")
            special(5, blobs[5], "entitlements")
            special(7, blobs[7], "DER entitlements")
        }
        return findings
    }
}

extension CodeSignature {
    /// The thin 64-bit slices of a program file (itself, or each slice of a universal file), with their architectures.
    public static func slices(_ data: Data) throws -> [(architecture: String, data: Data)] {
        guard data.count >= 8 else { throw fail("too short") }
        func name(_ cpu: UInt32, _ sub: UInt32) -> String {
            switch (cpu, sub & 0x00FF_FFFF) {
            case (0x0100_000C, 2): return "arm64e"
            case (0x0100_000C, _): return "arm64"
            case (0x0100_0007, _): return "x86_64"
            default: return String(format: "cpu-%x", cpu)
            }
        }
        switch data.b32(0) {
        case 0xCAFE_BABE:
            let count = Int(data.b32(4))
            guard count > 0, count <= 16, 8 + count * 20 <= data.count else { throw fail("slice table") }
            return try (0..<count).map { i in
                let r = 8 + i * 20, offset = Int(data.b32(r + 8)), size = Int(data.b32(r + 12))
                guard offset + size <= data.count else { throw fail("slice bounds") }
                return (name(data.b32(r), data.b32(r + 4)), data.subdata(in: offset..<(offset + size)))
            }
        default:
            guard data.u32(0) == 0xFEED_FACF else { throw fail("not a 64-bit program") }
            return [(name(data.u32(4), data.u32(8)), data)]
        }
    }
}

extension Data {
    func u32(_ at: Int) -> UInt32 {
        let i = startIndex + at
        return UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
    func b32(_ at: Int) -> UInt32 {
        let i = startIndex + at
        return UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }
}
