// What a program file says about itself that the signature claims don't: each slice's architecture and whether App
// Store encryption is on. Read only; nothing is executed. Slices come from CodeSignatureReader's checked slice table.

import Foundation

public struct ProgramFacts: Equatable, Sendable {
    public let architectures: [String]
    /// App Store encryption (a nonzero cryptid): such a program can't run anywhere it wasn't bought for.
    public let encrypted: Bool

    public init(architectures: [String], encrypted: Bool) { self.architectures = architectures; self.encrypted = encrypted }

    public enum Problem: Error, Equatable, Sendable { case notAProgram, malformed(String) }

    public static func read(_ data: Data) throws -> ProgramFacts {
        let bytes = Data(data)
        let ranges: [Range<Int>]
        do { ranges = try CodeSignatureReader.sliceRanges(bytes) } catch { throw Problem.notAProgram }
        var architectures: [String] = [], encrypted = false
        for range in ranges {
            let slice = bytes.subdata(in: range)
            architectures.append(architecture(slice))
            if try isEncrypted(slice) { encrypted = true }
        }
        return ProgramFacts(architectures: architectures, encrypted: encrypted)
    }

    static func architecture(_ slice: Data) -> String {
        switch (slice.u32(4), slice.u32(8) & 0x00FF_FFFF) {
        case (0x0100_000C, 2): return "arm64e"
        case (0x0100_000C, _): return "arm64"
        case (0x0100_0007, _): return "x86_64"
        case (let cpu, _): return String(format: "cpu-%x", cpu)
        }
    }

    static func isEncrypted(_ slice: Data) throws -> Bool {
        guard slice.count >= 32, slice.u32(0) == 0xFEED_FACF else { throw Problem.notAProgram }
        let commands = Int(slice.u32(16)), size = Int(slice.u32(20))
        guard size <= slice.count - 32, commands <= 4096 else { throw Problem.malformed("load commands") }
        var at = 32
        for _ in 0..<commands {
            guard at + 8 <= 32 + size else { throw Problem.malformed("load command") }
            let command = slice.u32(at), length = Int(slice.u32(at + 4))
            guard length >= 8, at + length <= 32 + size else { throw Problem.malformed("load command size") }
            // LC_ENCRYPTION_INFO_64: cryptoff, cryptsize, cryptid.
            if command == 0x2C, length >= 20, slice.u32(at + 16) != 0 { return true }
            at += length
        }
        return false
    }
}
