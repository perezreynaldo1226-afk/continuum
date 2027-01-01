// Makes an ordinary iPhone app program loadable inside another app: its file type becomes a library (MH_DYLIB), and
// its __PAGEZERO command, which only a main program may have, is replaced in place by the library's identity
// (LC_ID_DYLIB), so no byte moves and every file offset stays valid. Segments are numbered, and the chained-fixups
// table (what dyld patches at load) lists one entry per segment, so its count drops by one and __PAGEZERO's entry
// (always empty) is removed; its other offsets are from the table's own start and don't change. Programs in the
// older fixup format (rebase and bind opcodes, which name segments by number) are refused for now.
// Its starting point (LC_MAIN) stays, for the host to call. The result must then be signed again.
//
// Continuum's own code, written from the Mach-O format; it doesn't use or copy any other project's code.

import Foundation

public enum ProgramConverter {
    public struct Problem: Error, Equatable, CustomStringConvertible {
        public let reason: String
        public var description: String { reason }
    }

    /// Where the program starts, as an offset from its header (LC_MAIN's entryoff), if it has one.
    public static func entryOffset(_ program: Data) -> UInt64? {
        guard let commands = try? loadCommands(program) else { return nil }
        for (at, command, _) in commands where command == 0x8000_0028 { return u64(program, at + 8) }
        return nil
    }

    /// Whether a thin arm64 program is already a library.
    public static func isLibrary(_ program: Data) -> Bool { program.count >= 16 && program.u32(12) == 6 }

    /// The converted program. `name`: the library name it takes (kept short; it must fit where __PAGEZERO was).
    public static func convert(_ program: Data, name: String = "@rpath/continuum-hosted") throws -> Data {
        guard program.count >= 32, program.u32(0) == 0xFEED_FACF, program.u32(4) == 0x0100_000C else {
            throw Problem(reason: "only a single arm64 program can be converted")
        }
        guard program.u32(12) == 2 else { throw Problem(reason: "it isn't an app program") }
        let commands = try loadCommands(program)
        guard commands.contains(where: { $0.command == 0x8000_0028 }) else { throw Problem(reason: "it has no starting point (LC_MAIN)") }
        guard !commands.contains(where: { $0.command == 0x0D }) else { throw Problem(reason: "it already has a library identity") }
        guard let zero = commands.first(where: { $0.command == 0x19 && segmentName(program, $0.at) == "__PAGEZERO" }) else {
            throw Problem(reason: "it has no __PAGEZERO to replace")
        }
        // segment_command_64: vmaddr at 24, fileoff at 40, filesize at 48, nsects at 64. __PAGEZERO maps nothing from the file.
        guard u64(program, zero.at + 24) == 0, u64(program, zero.at + 40) == 0, u64(program, zero.at + 48) == 0, program.u32(zero.at + 64) == 0 else {
            throw Problem(reason: "its __PAGEZERO holds something")
        }
        let nameBytes = Data(name.utf8) + Data([0])
        guard 24 + nameBytes.count <= zero.size, zero.size % 8 == 0 else { throw Problem(reason: "the library name doesn't fit") }

        // __PAGEZERO must be segment 0, the numbering the fixups use.
        guard commands.first(where: { $0.command == 0x19 })?.at == zero.at else { throw Problem(reason: "its __PAGEZERO isn't its first segment") }
        let segments = commands.filter { $0.command == 0x19 }.count
        for old in commands where old.command == 0x22 || old.command == 0x8000_0022 {
            // LC_DYLD_INFO: rebase at 8/12, bind 16/20, weak bind 24/28, lazy bind 32/36.
            if [12, 20, 28, 36].contains(where: { program.u32(old.at + $0) != 0 }) {
                throw Problem(reason: "it uses the older fixup format, which isn't supported yet")
            }
        }
        var out = program
        if let fixups = commands.first(where: { $0.command == 0x8000_0034 }) {
            let base = Int(program.u32(fixups.at + 8)), size = Int(program.u32(fixups.at + 12))
            guard base + 28 <= program.count, size >= 28, base + size <= program.count else { throw Problem(reason: "its fixups run past the file") }
            let starts = base + Int(program.u32(base + 4))
            guard starts + 4 <= base + size else { throw Problem(reason: "its fixups are damaged") }
            let count = Int(program.u32(starts))
            guard count == segments, starts + 4 + 4 * count <= base + size else { throw Problem(reason: "its fixups don't match its segments") }
            guard program.u32(starts + 4) == 0 else { throw Problem(reason: "its __PAGEZERO has fixups") }
            var table = le(UInt32(count - 1))
            for index in 1..<count { table += le(program.u32(starts + 4 + 4 * index)) }
            table += le(0)    // the freed last slot
            out.replaceSubrange(starts..<(starts + 4 + 4 * count), with: table)
        }
        // LC_ID_DYLIB: cmd, cmdsize, name offset, timestamp, current and compatibility versions (1.0.0), the name.
        var identity = le(0x0D) + le(UInt32(zero.size)) + le(24) + le(0) + le(0x0001_0000) + le(0x0001_0000) + nameBytes
        identity += Data(count: zero.size - identity.count)
        out.replaceSubrange(zero.at..<(zero.at + zero.size), with: identity)
        out.replaceSubrange(12..<16, with: le(6))                            // MH_DYLIB
        let flags = program.u32(24) & ~UInt32(0x0020_0000)                   // not MH_PIE: a library is always placed freely
        out.replaceSubrange(24..<28, with: le(flags))
        return out
    }

    /// Every load command: where it is, what it is, how long. Refuses commands that run past their table.
    static func loadCommands(_ program: Data) throws -> [(at: Int, command: UInt32, size: Int)] {
        guard program.count >= 32 else { throw Problem(reason: "too short") }
        let count = Int(program.u32(16)), total = Int(program.u32(20))
        guard 32 + total <= program.count else { throw Problem(reason: "its load commands run past the file") }
        var list: [(Int, UInt32, Int)] = [], at = 32
        for _ in 0..<count {
            guard at + 8 <= 32 + total else { throw Problem(reason: "a load command runs past the table") }
            let command = program.u32(at), size = Int(program.u32(at + 4))
            guard size >= 8, at + size <= 32 + total else { throw Problem(reason: "a load command runs past the table") }
            list.append((at, command, size))
            at += size
        }
        guard at == 32 + total else { throw Problem(reason: "the load commands don't fill their table") }
        return list
    }

    static func segmentName(_ program: Data, _ at: Int) -> String {
        let bytes = program.subdata(in: (program.startIndex + at + 8)..<(program.startIndex + at + 24))
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    static func u64(_ data: Data, _ at: Int) -> UInt64 { UInt64(data.u32(at)) | UInt64(data.u32(at + 4)) << 32 }
    static func le(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
}
