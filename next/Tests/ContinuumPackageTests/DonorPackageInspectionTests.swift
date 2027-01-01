// From ChatGPT's mac/Tests/ContinuumMacCoreTests/PackageInspectionTests.swift at 418dacb9c9dec6667afd6308ca5df4262f7fd30e.
import Compression
import XCTest
@testable import ContinuumPackage

// Builds ZIP files byte by byte, so each hostile case is exactly what it says.
struct ZipFixture {
    struct Item {
        var name: String
        var data: Data
        var method: UInt16 = 8
        var mode: UInt32 = 0o100644
        var flags: UInt16 = 0x0800
        var crc: UInt32?
        var size: UInt32?
        var localName: String?
        var claimedCompressed: UInt32?
        var localFlags: UInt16?, localCRC: UInt32?, localSize: UInt32?
    }

    var items: [Item] = []
    var trailing = Data()

    mutating func add(_ name: String, _ data: Data = Data("x".utf8), method: UInt16 = 8) {
        items.append(Item(name: name, data: data, method: method))
    }

    mutating func folder(_ name: String) { items.append(Item(name: name, data: Data(), method: 0, mode: 0o40755)) }

    static func deflate(_ data: Data) -> Data {
        if data.isEmpty { return Data([0x03, 0x00]) }
        var out = Data(count: data.count + 1024)
        let n = out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, data.count + 1024,
                                          src.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        return out.prefix(n)
    }

    var bytes: Data {
        var out = Data(), directory = Data()
        for item in items {
            let packed = item.method == 8 ? ZipFixture.deflate(item.data) : item.data
            let crc = item.crc ?? CRC32.of(item.data)
            let size = item.size ?? UInt32(item.data.count)
            let name = Data(item.name.utf8), local = Data((item.localName ?? item.name).utf8)
            let offset = out.count
            let compressed = item.claimedCompressed ?? UInt32(packed.count)
            out.le32(0x0403_4B50); out.le16(20); out.le16(item.localFlags ?? item.flags); out.le16(item.method); out.le16(0); out.le16(0)
            out.le32(item.localCRC ?? crc); out.le32(compressed); out.le32(item.localSize ?? size); out.le16(UInt16(local.count)); out.le16(0)
            out.append(local); out.append(packed)
            directory.le32(0x0201_4B50); directory.le16(0x031E); directory.le16(20); directory.le16(item.flags)
            directory.le16(item.method); directory.le16(0); directory.le16(0); directory.le32(crc)
            directory.le32(compressed); directory.le32(size); directory.le16(UInt16(name.count))
            directory.le16(0); directory.le16(0); directory.le16(0); directory.le16(0); directory.le32(item.mode << 16)
            directory.le32(UInt32(offset)); directory.append(name)
        }
        let start = out.count
        out.append(directory)
        out.le32(0x0605_4B50); out.le16(0); out.le16(0); out.le16(UInt16(items.count)); out.le16(UInt16(items.count))
        out.le32(UInt32(directory.count)); out.le32(UInt32(start)); out.le16(0)
        out.append(trailing)
        return out
    }
}

extension Data {
    mutating func le16(_ v: UInt16) { append(UInt8(v & 0xFF)); append(UInt8(v >> 8)) }
    mutating func le32(_ v: UInt32) { for s in stride(from: 0, to: 32, by: 8) { append(UInt8((v >> UInt32(s)) & 0xFF)) } }
}

extension ZipFixture {
    // A host app with two extensions and a framework.
    static func good() -> ZipFixture {
        var z = ZipFixture()
        z.folder("Payload/")
        z.folder("Payload/Example.app/")
        z.add("Payload/Example.app/Info.plist", PackageInspectionTests.app())
        z.add("Payload/Example.app/App", Data(repeating: 0xCF, count: 4096))
        z.add("Payload/Example.app/PlugIns/Share.appex/Info.plist", PackageInspectionTests.plist(["CFBundleIdentifier": "com.example.app.share", "CFBundleExecutable": "Share"], binary: true))
        z.add("Payload/Example.app/PlugIns/Share.appex/Share", Data(repeating: 1, count: 100), method: 0)
        z.add("Payload/Example.app/Extensions/Widget.appex/Info.plist", PackageInspectionTests.plist(["CFBundleIdentifier": "com.example.app.widget", "CFBundleExecutable": "Widget"]))
        z.add("Payload/Example.app/Extensions/Widget.appex/Widget", Data(repeating: 2, count: 100))
        z.add("Payload/Example.app/Frameworks/Kit.framework/Kit", Data(repeating: 3, count: 100))
        return z
    }
}

final class PackageInspectionTests: XCTestCase {
    static func plist(_ d: [String: Any], binary: Bool = false) -> Data {
        try! PropertyListSerialization.data(fromPropertyList: d, format: binary ? .binary : .xml, options: 0)
    }

    static func app(_ id: String = "com.example.app", executable: String = "App", extras: [String: Any] = [:]) -> Data {
        plist(["CFBundleIdentifier": id, "CFBundleExecutable": executable, "CFBundleShortVersionString": "1.0",
               "CFBundleVersion": "7", "MinimumOSVersion": "15.0", "CFBundleDisplayName": "Example"].merging(extras) { $1 })
    }


    func inspect(_ z: ZipFixture, limits: ZipLimits = ZipLimits()) -> Result<PackageEvidence, PackageProblem> {
        Result { try PackageInspection.inspect(data: z.bytes, limits: limits) }.mapError { $0 as! PackageProblem }
    }

    func refused(_ z: ZipFixture, _ expected: PackageProblem, limits: ZipLimits = ZipLimits(), file: StaticString = #filePath, line: UInt = #line) {
        switch inspect(z, limits: limits) {
        case .success: XCTFail("accepted", file: file, line: line)
        case let .failure(p): XCTAssertEqual(p, expected, file: file, line: line)
        }
    }

    // MARK: Accepted

    func testAGoodPackage() throws {
        let e = try inspect(ZipFixture.good()).get()
        XCTAssertEqual(e.appName, "Example.app")
        XCTAssertEqual(e.displayName, "Example")
        XCTAssertEqual(e.app, BundleEvidence(kind: .app, path: "", identifier: "com.example.app", version: "1.0", build: "7",
                                             executable: "App", minimumOS: "15.0"))
        XCTAssertEqual(e.extensions.map(\.path), ["Extensions/Widget.appex", "PlugIns/Share.appex"])
        XCTAssertEqual(e.extensions.map(\.identifier), ["com.example.app.widget", "com.example.app.share"])
        XCTAssertEqual(e.frameworks, 1)
        XCTAssertEqual(e.notes, [])
    }

    func testTheDigestIsOfTheBytesAndRepeatable() throws {
        let bytes = ZipFixture.good().bytes
        let a = try PackageInspection.inspect(data: bytes), b = try PackageInspection.inspect(data: bytes)
        XCTAssertEqual(a.sha256, b.sha256)
        XCTAssertEqual(a.size, bytes.count)
        var other = bytes
        other[other.count - 1] = 1          // The end record's comment length's high byte: no longer a ZIP.
        XCTAssertNotEqual(try? PackageInspection.inspect(data: other).sha256, a.sha256)
    }

    func testTheFileIsOnlyRead() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pkg-\(UUID().uuidString).ipa")
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = ZipFixture.good().bytes
        try bytes.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        let date = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        _ = try PackageInspection.inspect(url)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date, date)
    }

    func testNotesForWhatIsOutsideTheApp() throws {
        var z = ZipFixture.good()
        z.add("iTunesMetadata.plist", Data("<plist/>".utf8))
        z.add("SwiftSupport/iphoneos/libswiftCore.dylib")
        XCTAssertEqual(try inspect(z).get().notes, ["Also in the package, outside the app: SwiftSupport, iTunesMetadata.plist"])
    }

    // MARK: The archive

    func testNamesThatCouldLeaveAFolder() {
        for name in ["../evil", "Payload/../../evil", "/etc/passwd", "Payload/Example.app/./x", "Payload//x", "Payload\\x",
                     "Payload/Example.app/x\u{0}y"] {
            var z = ZipFixture.good()
            z.add(name)
            refused(z, .archive(.unsafeName(name)))
        }
    }

    func testLinks() {
        var z = ZipFixture.good()
        z.items.append(.init(name: "Payload/Example.app/link", data: Data("/etc".utf8), method: 0, mode: 0o120777))
        refused(z, .archive(.link("Payload/Example.app/link")))
    }

    func testTwoEntriesForOneName() {
        var z = ZipFixture.good()
        z.add("Payload/Example.app/App")
        refused(z, .archive(.duplicate("Payload/Example.app/App")))
        var c = ZipFixture.good()
        c.add("Payload/Example.app/app")
        refused(c, .archive(.duplicate("Payload/Example.app/app")))
        var u = ZipFixture.good()
        u.add("Payload/Example.app/caf\u{E9}")
        u.add("Payload/Example.app/cafe\u{301}")
        refused(u, .archive(.duplicate("Payload/Example.app/cafe\u{301}")))
    }

    func testEncryptionAndUnknownMethods() {
        var z = ZipFixture.good()
        z.items[2].flags |= 1
        refused(z, .archive(.unsupported("encryption")))
        var m = ZipFixture.good()
        m.items[2].method = 12
        refused(m, .archive(.unsupported("compression method 12")))
    }

    func testAChecksumOrSizeThatDisagrees() {
        var z = ZipFixture.good()
        z.items[2].crc = 1
        refused(z, .archive(.damaged("checksum of Payload/Example.app/Info.plist")))
        var s = ZipFixture.good()
        s.items[2].size = UInt32(s.items[2].data.count + 5)
        refused(s, .archive(.damaged("size of Payload/Example.app/Info.plist")))
    }

    func testALocalNameThatDisagrees() {
        var z = ZipFixture.good()
        z.items[3].localName = "Payload/Example.app/Other"
        refused(z, .archive(.damaged("local header of Payload/Example.app/App")))
    }

    func testLocalHeadersMustAgreeWithTheDirectory() {
        for change in [{ (i: inout ZipFixture.Item) in i.localFlags = 0 }, { $0.localCRC = 7 }, { $0.localSize = 1 }] {
            var z = ZipFixture.good()
            change(&z.items[3])
            refused(z, .archive(.damaged("local header of Payload/Example.app/App")))
        }
    }

    func testDataDescriptorsAreRefused() {
        var z = ZipFixture.good()
        z.items[3].flags |= 0x0008
        refused(z, .archive(.unsupported("data descriptors")))
    }

    func testAFileWithAFoldersName() {
        for (a, b) in [("Payload/Example.app/x", "Payload/Example.app/x/y"), ("Payload/Example.app/x/y", "Payload/Example.app/x"),
                       ("Payload/Example.app/X", "Payload/Example.app/x/y"), ("Payload/Example.app/Info.plist/z", nil)] {
            var z = ZipFixture.good()
            z.add(a)
            if let b { z.add(b) }
            refused(z, .archive(.duplicate(b ?? a)))
        }
        var folder = ZipFixture.good()
        folder.add("Payload/Example.app/x")
        folder.folder("Payload/Example.app/x/")
        refused(folder, .archive(.duplicate("Payload/Example.app/x/")))
    }

    func testEveryEntryIsChecked() {
        var z = ZipFixture.good()
        z.items[8].crc = 99            // The framework's file, which inspection doesn't otherwise read.
        refused(z, .archive(.damaged("checksum of Payload/Example.app/Frameworks/Kit.framework/Kit")))
    }

    func testOverlappingEntries() {
        // The Info.plist's stated data runs on into the next entry's header.
        var z = ZipFixture.good()
        z.items[2].method = 0
        z.items[2].claimedCompressed = UInt32(z.items[2].data.count + 40)
        z.items[2].size = z.items[2].claimedCompressed
        refused(z, .archive(.damaged("entries overlap: Payload/Example.app/Info.plist")))
    }

    func testBytesAfterTheEndAndTruncation() {
        var z = ZipFixture.good()
        z.trailing = Data("tail".utf8)
        refused(z, .archive(.damaged("no end record at the end")))
        let bytes = ZipFixture.good().bytes
        XCTAssertThrowsError(try PackageInspection.inspect(data: bytes.prefix(bytes.count - 10)))
        XCTAssertEqual(Result { try PackageInspection.inspect(data: Data("not a zip at all, just text".utf8)) }.mapError { $0 as! PackageProblem }
                        .failureValue, .archive(.notAZip))
    }

    func testZIP64IsRefused() {
        var z = ZipFixture.good()
        z.items[3].size = 0xFFFF_FFFF
        refused(z, .archive(.unsupported("ZIP64")))
    }

    func testLimits() {
        var few = ZipLimits(); few.entries = 3
        refused(ZipFixture.good(), .archive(.tooLarge("9 entries")), limits: few)
        var shallow = ZipLimits(); shallow.depth = 3
        refused(ZipFixture.good(), .archive(.tooLarge("depth of Payload/Example.app/PlugIns/Share.appex/Info.plist")), limits: shallow)
        var small = ZipLimits(); small.total = 1000
        refused(ZipFixture.good(), .archive(.tooLarge("uncompressed size")), limits: small)
        var bomb = ZipFixture.good()
        bomb.add("Payload/Example.app/zeros", Data(count: 4 << 20))
        var strict = ZipLimits(); strict.ratio = 10
        refused(bomb, .archive(.tooLarge("compression ratio of Payload/Example.app/zeros")), limits: strict)
        var read = ZipLimits(); read.read = 10
        refused(ZipFixture.good(), .archive(.tooLarge("Payload/Example.app/Info.plist to read")), limits: read)
    }

    // MARK: The app

    func testNoAppOrTwoApps() {
        var none = ZipFixture()
        none.add("Payload/readme.txt")
        refused(none, .noApp)
        var two = ZipFixture.good()
        two.add("Payload/Other.app/Info.plist", PackageInspectionTests.app("com.other"))
        refused(two, .severalApps)
    }

    func testInfoMissingUnreadableOrIncomplete() {
        var missing = ZipFixture.good()
        missing.items.remove(at: 2)
        refused(missing, .info("the app"))
        var garbage = ZipFixture.good()
        garbage.items[2].data = Data("not a plist".utf8)
        refused(garbage, .info("the app"))
        var noID = ZipFixture.good()
        noID.items[2].data = PackageInspectionTests.plist(["CFBundleExecutable": "App"])
        refused(noID, .info("the app"))
        var ext = ZipFixture.good()
        ext.items[4].data = PackageInspectionTests.plist(["CFBundleIdentifier": "com.example.app.share"])
        refused(ext, .info("PlugIns/Share.appex"))
    }

    func testExecutableMissingOrOutsideItsBundle() {
        var missing = ZipFixture.good()
        missing.items.remove(at: 3)
        refused(missing, .executableMissing("the app"))
        var path = ZipFixture.good()
        path.items[2].data = PackageInspectionTests.app(executable: "../App")
        refused(path, .executableMissing("the app"))
        var empty = ZipFixture.good()
        empty.items[3].data = Data()
        refused(empty, .executableMissing("the app"))
    }

    func testExtensionsMustBeNamedUnderTheApp() {
        var other = ZipFixture.good()
        other.items[4].data = PackageInspectionTests.plist(["CFBundleIdentifier": "com.someone.else", "CFBundleExecutable": "Share"])
        refused(other, .identifier("PlugIns/Share.appex"))
        var prefix = ZipFixture.good()
        prefix.items[4].data = PackageInspectionTests.plist(["CFBundleIdentifier": "com.example.appx", "CFBundleExecutable": "Share"])
        refused(prefix, .identifier("PlugIns/Share.appex"))
        var same = ZipFixture.good()
        same.items[4].data = PackageInspectionTests.plist(["CFBundleIdentifier": "com.example.app.widget", "CFBundleExecutable": "Share"])
        refused(same, .identifier("PlugIns/Share.appex"))
    }

    // MARK: Real packages, when given (never in the repository): CONTINUUM_TEST_IPA=path [CONTINUUM_TEST_SHA256=hex]

    func testARealPackage() throws {
        guard let path = ProcessInfo.processInfo.environment["CONTINUUM_TEST_IPA"] else { throw XCTSkip("no real package given") }
        let e = try PackageInspection.inspect(URL(fileURLWithPath: path))
        if let sha = ProcessInfo.processInfo.environment["CONTINUUM_TEST_SHA256"] { XCTAssertEqual(e.sha256, sha) }
        // Each part's claims against Apple's codesign on the same program's bytes.
        let zip = try ZipArchive(data: Data(contentsOf: URL(fileURLWithPath: path)))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("real-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for b in [e.app] + e.extensions {
            let name = "Payload/\(e.appName)/" + (b.path.isEmpty ? "" : b.path + "/") + b.executable
            let file = dir.appendingPathComponent(b.executable)
            try zip.read(try XCTUnwrap(zip.entry(name))).write(to: file)
            if case .failure(.unsigned)? = e.claims[b.path] {
                // codesign must agree that there is no signature.
                XCTAssertThrowsError(try Tools.codesign(file), b.path)
                print("PART", b.path.isEmpty ? "(app)" : b.path, "unsigned")
                continue
            }
            let claims = try XCTUnwrap(try e.claims[b.path]?.get())
            let (identifier, cdhash, ents) = try Tools.codesign(file)
            XCTAssertEqual(claims.identifier, identifier, b.path)
            XCTAssertTrue(claims.cdhashes.contains(cdhash), b.path)
            let mine = claims.entitlements.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? NSDictionary }
            let theirs = ents.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? NSDictionary }
            if claims.kind == .codeDirectoryOnly {
                // Observed: codesign reports no entitlements for a program with only a code directory, whatever it states.
                XCTAssertNil(theirs, b.path)
            } else {
                XCTAssertEqual(mine, theirs, b.path)
            }
            print("PART", b.path.isEmpty ? "(app)" : b.path, claims.identifier, claims.kind.rawValue, claims.cdhashes.count,
                  "slices", claims.entitlementKeys.count, "entitlement keys")
        }
        print("REAL", e.appName, e.app.identifier, e.app.version ?? "-", e.app.build ?? "-", e.app.minimumOS ?? "-",
              e.extensions.map(\.path), e.frameworks, e.notes, e.size)
    }
}

extension Result {
    var failureValue: Failure? { if case let .failure(f) = self { return f }; return nil }
}

/// Next's adaptation: reading a file through FileSource gives exactly what reading the same bytes in memory gives.
final class FileSourceEquivalenceTests: XCTestCase {
    func testAFileReadsTheSameAsItsBytes() throws {
        let bytes = ZipFixture.good().bytes
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("next-\(UUID().uuidString).ipa")
        try bytes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try PackageInspection.inspect(url), try PackageInspection.inspect(data: bytes))
        // A file that isn't the bytes it began as is refused, not inspected.
        var damaged = bytes
        damaged[damaged.count / 2] ^= 0xFF
        try damaged.write(to: url)
        XCTAssertThrowsError(try PackageInspection.inspect(url))
    }

    /// Added in Next (the donor's tests didn't cover it): bytes between the directory and its end record are refused.
    func testTheDirectoryMustEndAtItsEndRecord() throws {
        let bytes = ZipFixture.good().bytes
        let end = try XCTUnwrap((0...(bytes.count - 22)).last { at in
            bytes[at] == 0x50 && bytes[at + 1] == 0x4B && bytes[at + 2] == 0x05 && bytes[at + 3] == 0x06
        })
        let padded = bytes.prefix(end) + Data([0, 0, 0, 0]) + bytes.suffix(from: end)
        XCTAssertThrowsError(try PackageInspection.inspect(data: Data(padded))) {
            XCTAssertEqual($0 as? PackageProblem, .archive(.damaged("directory doesn't end at its end record")))
        }
    }

    func testARealPackageReadsTheSameBothWays() throws {
        guard let path = ProcessInfo.processInfo.environment["CONTINUUM_TEST_IPA"] else { throw XCTSkip("no real package given") }
        let url = URL(fileURLWithPath: path)
        XCTAssertEqual(try PackageInspection.inspect(url), try PackageInspection.inspect(data: Data(contentsOf: url)))
    }
}
