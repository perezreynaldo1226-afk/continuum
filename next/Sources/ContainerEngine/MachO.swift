// What a program file says about itself: its architectures, whether App Store encryption is on, and the entitlements
// its code signature claims. Read only; nothing is executed.

import Foundation

struct MachOSummary: Equatable {
    var architectures: [String] = []
    var encrypted = false
    var signed = false
    var entitlements: [String: Any]? = nil

    static func == (a: Self, b: Self) -> Bool {
        a.architectures == b.architectures && a.encrypted == b.encrypted && a.signed == b.signed
            && (a.entitlements.map { NSDictionary(dictionary: $0) } == b.entitlements.map { NSDictionary(dictionary: $0) })
    }

    enum Problem: Error { case notMachO, malformed(String) }

    static func read(_ data: Data) throws -> MachOSummary {
        guard data.count >= 8 else { throw Problem.notMachO }
        var summary = MachOSummary()
        switch data.b32(0) {
        case 0xCAFE_BABE, 0xCAFE_BABF:  // universal: big-endian header, then the slices
            let wide = data.b32(0) == 0xCAFE_BABF
            let count = Int(data.b32(4))
            guard count > 0, count <= 16 else { throw Problem.malformed("slice count") }
            for i in 0..<count {
                let record = 8 + i * (wide ? 32 : 20)
                guard record + (wide ? 32 : 20) <= data.count else { throw Problem.malformed("slice table") }
                let offset = wide ? Int(data.b32(record + 8)) << 32 | Int(data.b32(record + 12)) : Int(data.b32(record + 8))
                let size = wide ? Int(data.b32(record + 16)) << 32 | Int(data.b32(record + 20)) : Int(data.b32(record + 12))
                guard offset >= 0, size > 0, offset + size <= data.count else { throw Problem.malformed("slice bounds") }
                try summary.add(data.subdata(in: offset..<(offset + size)))
            }
        default:
            try summary.add(data)
        }
        return summary
    }

    private mutating func add(_ slice: Data) throws {
        guard slice.count >= 28 else { throw Problem.notMachO }
        let magic = slice.u32(0)
        guard magic == 0xFEED_FACF || magic == 0xFEED_FACE else { throw Problem.notMachO }
        let wide = magic == 0xFEED_FACF
        let cpu = slice.u32(4), subtype = slice.u32(8) & 0x00FF_FFFF
        architectures.append(Self.name(cpu: cpu, subtype: subtype))
        let commands = Int(slice.u32(16)), commandBytes = Int(slice.u32(20))
        var at = wide ? 32 : 28
        guard at + commandBytes <= slice.count else { throw Problem.malformed("load commands") }
        for _ in 0..<commands {
            guard at + 8 <= slice.count else { throw Problem.malformed("load command") }
            let command = slice.u32(at), size = Int(slice.u32(at + 4))
            guard size >= 8, at + size <= slice.count else { throw Problem.malformed("load command size") }
            switch command {
            case 0x21, 0x2C:  // LC_ENCRYPTION_INFO(_64): cryptid
                if size >= 20, slice.u32(at + 16) != 0 { encrypted = true }
            case 0x1D:  // LC_CODE_SIGNATURE
                let offset = Int(slice.u32(at + 8)), length = Int(slice.u32(at + 12))
                guard offset + length <= slice.count else { throw Problem.malformed("signature bounds") }
                signed = true
                if entitlements == nil { entitlements = Self.entitlements(slice.subdata(in: offset..<(offset + length))) }
            default: break
            }
            at += size
        }
    }

    /// The XML entitlements blob of a code signature (embedded signature, slot 5), if it has one.
    private static func entitlements(_ blob: Data) -> [String: Any]? {
        guard blob.count >= 12, blob.b32(0) == 0xFADE_0CC0 else { return nil }
        let count = Int(blob.b32(8))
        guard count <= 64, 12 + count * 8 <= blob.count else { return nil }
        for i in 0..<count where blob.b32(12 + i * 8) == 5 {
            let offset = Int(blob.b32(16 + i * 8))
            guard offset + 8 <= blob.count, blob.b32(offset) == 0xFADE_7171 else { return nil }
            let length = Int(blob.b32(offset + 4))
            guard length >= 8, offset + length <= blob.count else { return nil }
            return (try? PropertyListSerialization.propertyList(from: blob.subdata(in: (offset + 8)..<(offset + length)), format: nil))
                as? [String: Any]
        }
        return nil
    }

    static func name(cpu: UInt32, subtype: UInt32) -> String {
        switch (cpu, subtype) {
        case (0x0100_000C, 2): return "arm64e"
        case (0x0100_000C, _): return "arm64"
        case (0x0000_000C, _): return "armv7"
        case (0x0100_0007, _): return "x86_64"
        default: return String(format: "cpu-%x", cpu)
        }
    }
}
