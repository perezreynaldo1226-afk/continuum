// From ChatGPT's mac/Tests/ContinuumMacCoreTests/CodeSignatureTests.swift at 418dacb9c9dec6667afd6308ca5df4262f7fd30e.
// Adapted: tests that build and ad hoc sign a program with clang and codesign run only when
// CONTINUUM_ALLOW_ADHOC_FIXTURES=1 is set (not on the owner's Mac); the synthetic-structure tests always run.
import XCTest
@testable import ContinuumPackage

// Small real programs, built by clang and signed ad hoc by Apple's codesign in a temporary folder; every claim read is
// compared with what codesign itself prints. No certificate, key or device.
enum Tools {
    @discardableResult
    static func run(_ tool: String, _ args: [String], in dir: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = [tool] + args
        p.currentDirectoryURL = dir
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard p.terminationStatus == 0 else { throw XCTSkip("\(tool) failed: \(text.prefix(300))") }
        return text
    }

    // What codesign says: (identifier, CDHash for one arch, entitlements XML or nil).
    static func codesign(_ file: URL, arch: String? = nil) throws -> (String, String, Data?) {
        let dir = file.deletingLastPathComponent()
        let a = arch.map { ["--arch", $0] } ?? []
        let text = try run("codesign", ["-dvvv"] + a + [file.path], in: dir)
        func field(_ name: String) -> String? {
            text.split(separator: "\n").first { $0.hasPrefix(name + "=") }.map { String($0.dropFirst(name.count + 1)) }
        }
        let ents = dir.appendingPathComponent("ents-\(UUID().uuidString).plist")
        try run("codesign", ["-d"] + a + ["--entitlements", ents.path, "--xml", file.path], in: dir)
        let e = try? Data(contentsOf: ents)
        return (field("Identifier") ?? "", field("CDHash") ?? "", (e?.isEmpty ?? true) ? nil : e)
    }
}

final class CodeSignatureTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sig-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "int main(void) { return 0; }\n".write(to: dir.appendingPathComponent("m.c"), atomically: true, encoding: .utf8)
        let ents = ["com.apple.security.app-sandbox": true, "keychain-access-groups": ["TEAM.example.shared"]] as [String: Any]
        try PropertyListSerialization.data(fromPropertyList: ents, format: .xml, options: 0).write(to: dir.appendingPathComponent("e.plist"))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func program(_ name: String, archs: [String] = ["arm64"], identifier: String = "com.example.tool", entitlements: Bool = true) throws -> URL {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CONTINUUM_ALLOW_ADHOC_FIXTURES"] == "1",
                           "ad hoc signing fixtures are off (set CONTINUUM_ALLOW_ADHOC_FIXTURES=1 where that is allowed)")
        try Tools.run("clang", archs.flatMap { ["-arch", $0] } + ["-o", name, "m.c"], in: dir)
        try Tools.run("codesign", ["-f", "-s", "-", "-i", identifier] + (entitlements ? ["--entitlements", "e.plist"] : []) + [name], in: dir)
        return dir.appendingPathComponent(name)
    }

    func testClaimsMatchCodesign() throws {
        let url = try program("one")
        let c = try CodeSignatureReader.claims(Data(contentsOf: url))
        let (identifier, cdhash, ents) = try Tools.codesign(url)
        XCTAssertEqual(c.identifier, identifier)
        XCTAssertEqual(c.identifier, "com.example.tool")
        XCTAssertEqual(c.cdhashes, [cdhash])
        XCTAssertTrue(c.adhoc)
        XCTAssertFalse(c.hasCMS)
        XCTAssertEqual(c.kind, .adhoc)
        XCTAssertNil(c.teamID)
        XCTAssertEqual(c.entitlementKeys, ["com.apple.security.app-sandbox", "keychain-access-groups"])
        let mine = try PropertyListSerialization.propertyList(from: XCTUnwrap(c.entitlements), format: nil) as? NSDictionary
        let theirs = try PropertyListSerialization.propertyList(from: XCTUnwrap(ents), format: nil) as? NSDictionary
        XCTAssertEqual(mine, theirs)
    }

    func testAUniversalProgram() throws {
        let url = try program("fat", archs: ["arm64", "x86_64"])
        let c = try CodeSignatureReader.claims(Data(contentsOf: url))
        XCTAssertEqual(c.cdhashes.count, 2)
        let hashes = try ["arm64", "x86_64"].map { try Tools.codesign(url, arch: $0).1 }
        XCTAssertEqual(Set(c.cdhashes), Set(hashes))
    }

    func testSlicesThatDisagree() throws {
        let a = try program("a", archs: ["arm64"], identifier: "com.example.a")
        let b = try program("b", archs: ["x86_64"], identifier: "com.example.b")
        try Tools.run("lipo", ["-create", a.path, b.path, "-output", "ab"], in: dir)
        XCTAssertThrowsError(try CodeSignatureReader.claims(Data(contentsOf: dir.appendingPathComponent("ab")))) {
            XCTAssertEqual($0 as? SignatureProblem, .slicesDisagree)
        }
    }

    func testNoEntitlements() throws {
        let c = try CodeSignatureReader.claims(Data(contentsOf: program("plain", entitlements: false)))
        XCTAssertNil(c.entitlements)
        XCTAssertEqual(c.entitlementKeys, [])
    }

    func testUnsignedAndNotAProgram() throws {
        let url = try program("bare")
        try Tools.run("codesign", ["--remove-signature", "bare"], in: dir)
        XCTAssertThrowsError(try CodeSignatureReader.claims(Data(contentsOf: url))) { XCTAssertEqual($0 as? SignatureProblem, .unsigned) }
        XCTAssertThrowsError(try CodeSignatureReader.claims(Data("#!/bin/sh\n".utf8))) { XCTAssertEqual($0 as? SignatureProblem, .notAProgram) }
    }

    func testDamagedSignatures() throws {
        let good = try Data(contentsOf: program("dmg"))
        // Find the signature through the load command, then damage it in a few ways.
        var at = 32, off = 0, len = 0, command = 0
        for _ in 0..<Int(good.u32(16)) {
            if good.u32(at) == 0x1D { command = at; off = Int(good.u32(at + 8)); len = Int(good.u32(at + 12)) }
            at += Int(good.u32(at + 4))
        }
        XCTAssertGreaterThan(len, 0)
        var magic = good; magic[off] ^= 0xFF
        var length = good; length[off + 4] = 0x7F
        var count = good; count[off + 8] = 0x7F
        var past = good; past[command + 15] = 0x7F           // The signature's stated size, far past the file's end.
        // The first blob says it runs one byte past the superblob's end (still inside the file).
        var blob = good
        let superLength = Int(good.be32(off + 4)), first = Int(good.be32(off + 16))
        for (i, byte) in withUnsafeBytes(of: UInt32(superLength - first + 1).bigEndian, Array.init).enumerated() { blob[off + first + 4 + i] = byte }
        for bad in [magic, length, count, past, blob, good.prefix(off + 20)] {
            XCTAssertThrowsError(try CodeSignatureReader.claims(Data(bad)))
        }
    }

    func testAPackageCarriesTheClaims() throws {
        // A package whose app program is a real signed program.
        let url = try program("App")
        var z = ZipFixture()
        z.add("Payload/Example.app/Info.plist", PackageInspectionTests.app())
        z.add("Payload/Example.app/App", try Data(contentsOf: url))
        let e = try PackageInspection.inspect(data: z.bytes)
        guard case let .success(c)? = e.claims[""] else { return XCTFail() }
        XCTAssertEqual(c.identifier, "com.example.tool")
    }

    // Small synthetic structures: these boundary tests need no compiler or signing identity.
    private func be(_ n: UInt32) -> Data { Data(withUnsafeBytes(of: n.bigEndian, Array.init)) }
    private func beWide(_ n: UInt64) -> Data { Data(withUnsafeBytes(of: n.bigEndian, Array.init)) }
    private func le(_ n: UInt32) -> Data { Data(withUnsafeBytes(of: n.littleEndian, Array.init)) }

    private func fat64(_ ranges: [(UInt64, UInt64)]) -> Data {
        var d = be(0xCAFE_BABF) + be(UInt32(ranges.count))
        for (offset, size) in ranges {
            d += be(0) + be(0) + beWide(offset) + beWide(size) + be(0) + be(0)
        }
        d += Data(repeating: 0, count: 128)
        return d
    }

    func testFat64RangesAreCheckedBeforeConversion() throws {
        XCTAssertEqual(try CodeSignatureReader.sliceRanges(fat64([(72, 8), (80, 8)])), [72..<80, 80..<88])
        for bad in [fat64([(UInt64.max, 8)]), fat64([(40, UInt64.max)]), fat64([(8, 8)])] {
            XCTAssertThrowsError(try CodeSignatureReader.sliceRanges(bad)) {
                XCTAssertEqual($0 as? SignatureProblem, .malformed("slice range"))
            }
        }
        XCTAssertThrowsError(try CodeSignatureReader.sliceRanges(Data(fat64([(72, 8), (80, 8)]).prefix(40)))) {
            XCTAssertEqual($0 as? SignatureProblem, .malformed("slice table"))
        }
        XCTAssertThrowsError(try CodeSignatureReader.sliceRanges(fat64([(72, 16), (80, 8)]))) {
            XCTAssertEqual($0 as? SignatureProblem, .malformed("overlapping slices"))
        }
    }

    func testUndersizedSignatureCommandIsRefused() {
        // A Mach-O with a command that claims to be 8 bytes rather than the required 16.
        var d = le(0xFEED_FACF) + Data(repeating: 0, count: 12)
        d += le(1) + le(8) + Data(repeating: 0, count: 8)
        d += le(0x1D) + le(8)
        XCTAssertThrowsError(try CodeSignatureReader.claims(d)) {
            XCTAssertEqual($0 as? SignatureProblem, .malformed("signature command size"))
        }
    }

    func testSuperblobRejectsAliasAndOverlappingSlots() {
        func blob(_ secondType: UInt32, _ secondOffset: UInt32) -> Data {
            var d = be(0xFADE_0CC0) + be(44) + be(2)
            d += be(1) + be(28) + be(secondType) + be(secondOffset)
            d += be(0xFADE_0B01) + be(16) + be(0xFADE_0B01) + be(8)
            return d
        }
        for (data, reason) in [(blob(1, 36), "duplicate blob slot"),
                               (blob(2, 28), "overlapping blobs"),
                               (blob(2, 36), "overlapping blobs"),
                               (blob(2, 12), "blob offset")] {
            XCTAssertThrowsError(try CodeSignatureReader.superBlob(data)) {
                XCTAssertEqual($0 as? SignatureProblem, .malformed(reason))
            }
        }
    }

}
