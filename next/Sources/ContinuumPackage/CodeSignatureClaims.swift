// From ChatGPT's mac/Sources/ContinuumMacCore/CodeSignatureClaims.swift at 418dacb9c9dec6667afd6308ca5df4262f7fd30e, unchanged.
import CryptoKit
import Foundation

// What a program's embedded code signature claims, read from its bytes: identifier, team, whether it is ad hoc,
// whether it carries a CMS signature, the code directory's hash (cdhash) and the entitlements it states.
// CLAIMS ONLY: nothing here checks that the signature is valid, that the code matches its hashes, or that any
// certificate or profile allows these entitlements. That is verification, done by Apple's codesign on a staged copy.
// Every slice of a universal program must claim the same identifier, team, kind and entitlements, or the program is
// refused; each slice has its own cdhash.
public struct SignatureClaims: Equatable, Sendable {
    // Ad hoc (flagged so in the code directory), signed with a CMS signature, or only a code directory: codesign calls
    // the last "no signature", and on the real candidate's widget it called that program's entitlements invalid.
    public enum Kind: String, Equatable, Sendable { case adhoc, cms, codeDirectoryOnly }
    public var kind: Kind { hasCMS ? .cms : adhoc ? .adhoc : .codeDirectoryOnly }

    public let identifier: String
    public let teamID: String?
    public let adhoc: Bool
    public let hasCMS: Bool
    public let cdhashes: [String]               // One per slice, hex, as codesign shows it: the first 20 bytes of the SHA-256 code directory's hash.
    public let entitlements: Data?              // The XML entitlements blob as written, if any.
    public let entitlementKeys: [String]
}

public enum SignatureProblem: Error, Equatable, Sendable {
    case notAProgram
    case unsigned
    case malformed(String)
    case slicesDisagree
}

public enum CodeSignatureReader {
    static let mostSlices = 8

    public static func claims(_ data: Data) throws -> SignatureClaims {
        // Data slices can have a nonzero startIndex; normalize before using byte offsets.
        let bytes = Data(data)
        let slices = try sliceRanges(bytes)
        let all = try slices.map { try claims(slice: bytes.subdata(in: $0)) }
        guard let first = all.first else { throw SignatureProblem.notAProgram }
        guard all.allSatisfy({ $0.identifier == first.identifier && $0.teamID == first.teamID && $0.adhoc == first.adhoc &&
                               $0.hasCMS == first.hasCMS && $0.entitlements == first.entitlements }) else { throw SignatureProblem.slicesDisagree }
        return SignatureClaims(identifier: first.identifier, teamID: first.teamID, adhoc: first.adhoc, hasCMS: first.hasCMS,
                               cdhashes: all.flatMap(\.cdhashes), entitlements: first.entitlements, entitlementKeys: first.entitlementKeys)
    }

    static func sliceRanges(_ d: Data) throws -> [Range<Int>] {
        switch d.be32(0) {
        case 0xCAFE_BABE, 0xCAFE_BABF:
            let wide = d.be32(0) == 0xCAFE_BABF
            let n = Int(d.be32(4))
            guard n > 0, n <= mostSlices else { throw SignatureProblem.malformed("slice count") }
            let stride = wide ? 32 : 20, tableEnd = 8 + n * (wide ? 32 : 20)
            guard tableEnd <= d.count else { throw SignatureProblem.malformed("slice table") }
            var ranges: [Range<Int>] = []
            for i in 0..<n {
                let at = 8 + i * stride
                let rawOffset = wide ? d.be64(at + 8) : UInt64(d.be32(at + 8))
                let rawSize = wide ? d.be64(at + 16) : UInt64(d.be32(at + 12))
                guard let offset = Int(exactly: rawOffset), let size = Int(exactly: rawSize),
                      offset >= tableEnd, size > 0, offset <= d.count, size <= d.count - offset else {
                    throw SignatureProblem.malformed("slice range")
                }
                let range = offset ..< offset + size
                guard !ranges.contains(where: { $0.overlaps(range) }) else { throw SignatureProblem.malformed("overlapping slices") }
                ranges.append(range)
            }
            return ranges
        default:
            guard d.u32(0) == 0xFEED_FACF else { throw SignatureProblem.notAProgram }
            return [0 ..< d.count]
        }
    }

    static func claims(slice d: Data) throws -> SignatureClaims {
        guard d.u32(0) == 0xFEED_FACF else { throw SignatureProblem.notAProgram }
        let commands = Int(d.u32(16)), size = Int(d.u32(20))
        guard d.count >= 32, size <= d.count - 32, commands <= 4096, commands <= size / 8 else { throw SignatureProblem.malformed("load commands") }
        var at = 32, signature: Range<Int>?
        for _ in 0..<commands {
            guard at <= 32 + size - 8 else { throw SignatureProblem.malformed("load command header") }
            let cmd = d.u32(at), length = Int(d.u32(at + 4))
            guard length >= 8, at + length <= 32 + size else { throw SignatureProblem.malformed("load command") }
            if cmd == 0x1D {                         // LC_CODE_SIGNATURE
                guard signature == nil else { throw SignatureProblem.malformed("two signatures") }
                guard length == 16 else { throw SignatureProblem.malformed("signature command size") }
                let off = Int(d.u32(at + 8)), len = Int(d.u32(at + 12))
                guard len > 0, off >= 32 + size, off <= d.count, len <= d.count - off else { throw SignatureProblem.malformed("signature range") }
                signature = off ..< off + len
            }
            at += length
        }
        guard at == 32 + size else { throw SignatureProblem.malformed("load commands size") }
        guard let range = signature else { throw SignatureProblem.unsigned }
        return try superBlob(d.subdata(in: range))
    }

    static func superBlob(_ s: Data) throws -> SignatureClaims {
        guard s.be32(0) == 0xFADE_0CC0 else { throw SignatureProblem.malformed("superblob") }
        let length = Int(s.be32(4)), count = Int(s.be32(8))
        guard length >= 12, length <= s.count, count <= 64, 12 + count * 8 <= length else { throw SignatureProblem.malformed("superblob size") }
        var directories: [(type: UInt32, blob: Data)] = [], entitlements: Data?, cms: Data?
        let tableEnd = 12 + count * 8
        var slots = Set<UInt32>(), ranges: [Range<Int>] = []
        for i in 0..<count {
            let type = s.be32(12 + i * 8), offset = Int(s.be32(16 + i * 8))
            guard slots.insert(type).inserted else { throw SignatureProblem.malformed("duplicate blob slot") }
            guard offset >= tableEnd, offset <= length - 8 else { throw SignatureProblem.malformed("blob offset") }
            let blobLength = Int(s.be32(offset + 4))
            guard blobLength >= 8, blobLength <= length - offset else { throw SignatureProblem.malformed("blob length") }
            let range = offset ..< offset + blobLength
            guard !ranges.contains(where: { $0.overlaps(range) }) else { throw SignatureProblem.malformed("overlapping blobs") }
            ranges.append(range)
            let blob = s.subdata(in: range), magic = blob.be32(0)
            switch (type, magic) {
            case (0, 0xFADE_0C02), (0x1000 ... 0x1004, 0xFADE_0C02): directories.append((type, blob))
            case (5, 0xFADE_7171): entitlements = blob.subdata(in: 8 ..< blob.count)
            case (0x10000, 0xFADE_0B01): cms = blob.subdata(in: 8 ..< blob.count)
            default: break
            }
        }
        // The SHA-256 code directory (hash type 2) is the one iOS uses; a program without one isn't accepted here.
        guard let cd = directories.map(\.blob).first(where: { $0.count > 40 && $0[$0.startIndex + 37] == 2 }) else {
            throw SignatureProblem.malformed("no SHA-256 code directory")
        }
        let version = cd.be32(8), flags = cd.be32(12), identOffset = Int(cd.be32(20))
        guard let identifier = cString(cd, identOffset) else { throw SignatureProblem.malformed("identifier") }
        var team: String?
        if version >= 0x20200, cd.count >= 52 {
            let teamOffset = Int(cd.be32(48))
            if teamOffset != 0 { guard let t = cString(cd, teamOffset) else { throw SignatureProblem.malformed("team") }; team = t }
        }
        var keys: [String] = []
        if let e = entitlements {
            guard let plist = (try? PropertyListSerialization.propertyList(from: e, format: nil)) as? [String: Any] else {
                throw SignatureProblem.malformed("entitlements")
            }
            keys = plist.keys.sorted()
        }
        let cdhash = SHA256.hash(data: cd).prefix(20).map { String(format: "%02x", $0) }.joined()
        return SignatureClaims(identifier: identifier, teamID: team, adhoc: flags & 0x2 != 0, hasCMS: (cms?.count ?? 0) > 0,
                               cdhashes: [cdhash], entitlements: entitlements, entitlementKeys: keys)
    }

    static func cString(_ d: Data, _ at: Int) -> String? {
        guard at > 0, at < d.count else { return nil }
        let start = d.startIndex + at
        guard let end = d[start...].firstIndex(of: 0), end - start <= 1024 else { return nil }
        return String(data: d[start ..< end], encoding: .utf8)
    }
}

extension Data {
    func be32(_ at: Int) -> UInt32 {
        guard at >= 0, at + 4 <= count else { return 0 }
        let i = startIndex + at
        return UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }

    func be64(_ at: Int) -> UInt64 { UInt64(be32(at)) << 32 | UInt64(be32(at + 4)) }
}
