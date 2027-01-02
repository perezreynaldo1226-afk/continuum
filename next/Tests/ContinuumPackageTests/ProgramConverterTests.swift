#if os(macOS)
import ContinuumPackage
import XCTest

/// Converting an app program to a loadable one: only the header's type and flags and the __PAGEZERO command change,
/// in place; Apple's own tool reads the result as a library with our identity; everything else is byte for byte
/// the same. Programs are built with the iPhone SDK; nothing is signed or run here.
final class ProgramConverterTests: XCTestCase {
    func build(_ arguments: [String]) throws -> Data {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("continuum-convert-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("main.c")
        try Data("#include <stdio.h>\nint main(int argc, char **argv) { puts(\"hi\"); return 0; }\n".utf8).write(to: source)
        let out = folder.appendingPathComponent("program")
        let clang = Process()
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        clang.arguments = ["--sdk", "iphoneos", "clang", "-arch", "arm64", "-mios-version-min=16.0"] + arguments + [source.path, "-o", out.path]
        try clang.run(); clang.waitUntilExit()
        XCTAssertEqual(clang.terminationStatus, 0)
        return try Data(contentsOf: out)
    }

    func otool(_ program: Data) throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("continuum-otool-\(UUID().uuidString)")
        try program.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["otool", "-h", "-l", file.path]
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return output
    }

    func checkConversion(_ program: Data, file: StaticString = #filePath, line: UInt = #line) throws {
        let converted = try ProgramConverter.convert(program)
        XCTAssertEqual(converted.count, program.count, file: file, line: line)
        XCTAssertTrue(ProgramConverter.isLibrary(converted), file: file, line: line)
        XCTAssertEqual(ProgramConverter.entryOffset(converted), ProgramConverter.entryOffset(program), "the starting point stays", file: file, line: line)
        // Only the header's type and flags and the one command differ.
        let pagezero = try XCTUnwrap(program.range(of: Data("__PAGEZERO".utf8))).lowerBound - 8
        // …and the chained-fixups segment table.
        let fixups = fixupsTable(program)
        let changed = (0..<program.count).filter { program[$0] != converted[$0] }
        XCTAssertTrue(changed.allSatisfy { (12..<16).contains($0) || (24..<28).contains($0) || (pagezero..<pagezero + 72).contains($0) || fixups.contains($0) },
                      "bytes outside the header, __PAGEZERO and the fixups table changed", file: file, line: line)
        if !fixups.isEmpty {
            XCTAssertEqual(converted.u32le(fixups.lowerBound), program.u32le(fixups.lowerBound) - 1, "one segment fewer", file: file, line: line)
            XCTAssertEqual(converted.u32le(fixups.lowerBound + 4), program.u32le(fixups.lowerBound + 8), "entries move down by one", file: file, line: line)
        }
        let listing = try otool(converted)
        XCTAssertTrue(listing.contains("DYLIB"), listing, file: file, line: line)
        XCTAssertTrue(listing.contains("cmd LC_ID_DYLIB") && listing.contains("@rpath/continuum-hosted"), listing, file: file, line: line)
        XCTAssertFalse(listing.contains("__PAGEZERO"), file: file, line: line)
        XCTAssertTrue(listing.contains("cmd LC_MAIN"), file: file, line: line)
    }

    /// The byte range of the chained-fixups segment table (count and offsets), if any.
    func fixupsTable(_ program: Data) -> Range<Int> {
        var at = 32
        for _ in 0..<Int(program.u32le(16)) {
            if program.u32le(at) == 0x8000_0034 {
                let base = Int(program.u32le(at + 8)), starts = base + Int(program.u32le(base + 4))
                return starts..<(starts + 4 + 4 * Int(program.u32le(starts)))
            }
            at += Int(program.u32le(at + 4))
        }
        return 0..<0
    }

    func testAnAppProgramBecomesALibraryInPlace() throws {
        let program = try build([])
        XCTAssertFalse(ProgramConverter.isLibrary(program))
        XCTAssertNotNil(ProgramConverter.entryOffset(program))
        try checkConversion(program)
    }

    func testWhatIsRefused() throws {
        let library = try build(["-dynamiclib"])
        XCTAssertThrowsError(try ProgramConverter.convert(library)) { XCTAssertEqual(($0 as? ProgramConverter.Problem)?.reason, "it isn't an app program") }
        let program = try build([])
        XCTAssertThrowsError(try ProgramConverter.convert(try ProgramConverter.convert(program)), "converting twice")
        XCTAssertThrowsError(try ProgramConverter.convert(Data(program.prefix(40))), "cut short")
        var fat = program
        fat.replaceSubrange(0..<4, with: Data([0xCA, 0xFE, 0xBA, 0xBE]))
        XCTAssertThrowsError(try ProgramConverter.convert(fat))
        // A __PAGEZERO that holds file contents is not replaced.
        var filled = program
        let at = try XCTUnwrap(program.range(of: Data("__PAGEZERO".utf8))).lowerBound - 8
        filled[at + 48] = 1
        XCTAssertThrowsError(try ProgramConverter.convert(filled)) { XCTAssertEqual(($0 as? ProgramConverter.Problem)?.reason, "its __PAGEZERO holds something") }
        // A long library name that wouldn't fit is refused.
        XCTAssertThrowsError(try ProgramConverter.convert(program, name: String(repeating: "x", count: 60)))
    }

    /// Every app program in a real package converts (CONTINUUM_TEST_IPA).
    func testRealAppProgramsConvert() throws {
        guard let path = ProcessInfo.processInfo.environment["CONTINUUM_TEST_IPA"] else { throw XCTSkip("Set CONTINUUM_TEST_IPA to a package.") }
        let zip = try ZipArchive(source: try FileSource(URL(fileURLWithPath: path)))
        var converted = 0
        for entry in zip.entries where !entry.isDirectory && entry.size >= 4096 {
            let bytes = try zip.read(entry)
            guard bytes.count >= 16, bytes.u32le(0) == 0xFEED_FACF, bytes.u32le(12) == 2 else { continue }
            try checkConversion(bytes)
            converted += 1
        }
        XCTAssertGreaterThan(converted, 0, "the package has app programs")
        print("CONVERTED \(converted) app programs")
    }
}

private extension Data {
    func u32le(_ at: Int) -> UInt32 { (0..<4).reduce(UInt32(0)) { $0 | UInt32(self[startIndex + at + $1]) << (8 * UInt32($1)) } }
}
#endif
