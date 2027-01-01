import ContinuumCore
import XCTest
@testable import SigningEngine
@testable import ContainerEngine
@testable import ContinuumPackage

final class SigningEngineTests: XCTestCase {
    func report(_ parts: [(PackageReport.Part.Kind, String, String)]) -> PackageReport {
        PackageReport(digest: PackageDigest(size: 1, sha256: String(repeating: "0", count: 64)), appFolder: "A.app", name: "A",
                      parts: parts.map { .init(kind: $0.0, path: $0.1, identifier: $0.2, executable: "x", version: "1", minimumOS: "16.0",
                                               architectures: ["arm64"], encrypted: false, signed: false, entitlementKeys: []) },
                      notes: [])
    }

    let continuumLike: [(PackageReport.Part.Kind, String, String)] = [
        (.app, "", "com.kdt.livecontainer"),
        (.appExtension, "PlugIns/LiveProcess.appex", "com.kdt.livecontainer.LiveProcess"),
        (.appExtension, "PlugIns/ShareExtension.appex", "com.kdt.livecontainer.ShareExtension"),
        (.framework, "Frameworks/SideStoreApp.framework", "com.SideStore.SideStore"),
    ]

    func testNewPartsFollowTheInstalledScheme() throws {
        let plan = try SigningEngine().plan(report(continuumLike), team: "ABCDE12345", existing: [:])
        XCTAssertEqual(plan.map(\.installedIdentifier), ["com.kdt.livecontainer.ABCDE12345",
                                                         "com.kdt.livecontainer.ABCDE12345.LiveProcess",
                                                         "com.kdt.livecontainer.ABCDE12345.ShareExtension"])
        XCTAssertEqual(plan.map(\.path), ["", "PlugIns/LiveProcess.appex", "PlugIns/ShareExtension.appex"])  // frameworks aren't provisioned
    }

    func testExistingIdentifiersAreKeptSoDataStays() throws {
        let existing = ["com.kdt.livecontainer": "com.kdt.livecontainer.ZZZZZ00000",
                        "com.kdt.livecontainer.LiveProcess": "com.kdt.livecontainer.ZZZZZ00000.LiveProcess"]
        let plan = try SigningEngine().plan(report(continuumLike), team: "ZZZZZ00000", existing: existing)
        XCTAssertEqual(plan.map(\.installedIdentifier), ["com.kdt.livecontainer.ZZZZZ00000",
                                                         "com.kdt.livecontainer.ZZZZZ00000.LiveProcess",
                                                         "com.kdt.livecontainer.ZZZZZ00000.ShareExtension"])
    }

    func testPlansThatCantBeRightAreRefused() {
        let engine = SigningEngine()
        XCTAssertThrowsError(try engine.plan(report(continuumLike), team: "short", existing: [:]))
        XCTAssertThrowsError(try engine.plan(report(continuumLike), team: "abcde12345", existing: [:]))
        // An extension not named under its app.
        XCTAssertThrowsError(try engine.plan(report([(.app, "", "a.b"), (.appExtension, "PlugIns/X.appex", "c.d.x")]), team: "ABCDE12345", existing: [:]))
        // An existing identifier outside the app's.
        XCTAssertThrowsError(try engine.plan(report(continuumLike), team: "ABCDE12345",
                                             existing: ["com.kdt.livecontainer.LiveProcess": "com.other.thing"]))
        // Two parts mapped onto one identifier.
        XCTAssertThrowsError(try engine.plan(report(continuumLike), team: "ABCDE12345",
                                             existing: ["com.kdt.livecontainer.LiveProcess": "com.kdt.livecontainer.ABCDE12345.ShareExtension"]))
        XCTAssertThrowsError(try engine.plan(report(continuumLike), team: "ABCDE12345",
                                             existing: ["com.kdt.livecontainer": "com.kdt.livecontainer.ABCDE12345.bad..name"]))
    }
}

// MARK: Preparing real packages


/// A minimal ZIP writer (stored entries) so tests can make packages no ordinary tool would.
enum TestZip {
    static func make(_ entries: [(name: String, data: Data, mode: UInt32)]) -> Data {
        var out = Data(), directory = Data()
        func u16(_ v: Int, _ d: inout Data) { d.append(UInt8(v & 0xFF)); d.append(UInt8(v >> 8 & 0xFF)) }
        func u32(_ v: UInt32, _ d: inout Data) { for s in [0, 8, 16, 24] { d.append(UInt8(v >> UInt32(s) & 0xFF)) } }
        for entry in entries {
            let name = Data(entry.name.utf8), crc = CRC32.of(entry.data), offset = UInt32(out.count)
            u32(0x0403_4B50, &out); u16(20, &out); u16(0, &out); u16(0, &out); u32(0, &out)
            u32(crc, &out); u32(UInt32(entry.data.count), &out); u32(UInt32(entry.data.count), &out)
            u16(name.count, &out); u16(0, &out); out.append(name); out.append(entry.data)
            u32(0x0201_4B50, &directory); u16(0x031E, &directory); u16(20, &directory); u16(0, &directory); u16(0, &directory)
            u32(0, &directory); u32(crc, &directory); u32(UInt32(entry.data.count), &directory); u32(UInt32(entry.data.count), &directory)
            u16(name.count, &directory); u16(0, &directory); u16(0, &directory); u16(0, &directory); u16(0, &directory)
            u32(entry.mode << 16, &directory); u32(offset, &directory); directory.append(name)
        }
        let start = UInt32(out.count)
        out.append(directory)
        u32(0x0605_4B50, &out); u16(0, &out); u16(0, &out); u16(entries.count, &out); u16(entries.count, &out)
        u32(UInt32(directory.count), &out); u32(start, &out); u16(0, &out)
        return out
    }
}

final class PrepareTests: XCTestCase {
    var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("continuum-next-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    func plist(_ values: [String: Any]) -> Data { try! PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0) }

    func machO() -> Data {
        var data = Data()
        for value: UInt32 in [0xFEED_FACF, 0x0100_000C, 0, 2, 0, 0, 0, 0] { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }

    func package(_ entries: [(String, Data, UInt32)]) throws -> URL {
        let url = folder.appendingPathComponent(UUID().uuidString + ".ipa")
        try TestZip.make(entries.map { (name: $0.0, data: $0.1, mode: $0.2) }).write(to: url)
        return url
    }

    var appWithExtension: [(String, Data, UInt32)] {
        [("Payload/A.app/Info.plist", plist(["CFBundleIdentifier": "org.example.a", "CFBundleExecutable": "A"]), 0o100644),
         ("Payload/A.app/A", machO(), 0o100755),
         ("Payload/A.app/_CodeSignature/CodeResources", Data("old".utf8), 0o100644),
         ("Payload/A.app/embedded.mobileprovision", Data("old".utf8), 0o100644),
         ("Payload/A.app/PlugIns/W.appex/Info.plist", plist(["CFBundleIdentifier": "org.example.a.widget", "CFBundleExecutable": "W"]), 0o100644),
         ("Payload/A.app/PlugIns/W.appex/W", machO(), 0o100755),
         ("Payload/A.app/PlugIns/W.appex/_CodeSignature/CodeResources", Data("old".utf8), 0o100644)]
    }

    func testAPackageIsUnpackedRenamedAndCheckedWithoutSigning() throws {
        let ipa = try package(appWithExtension)
        let report = try ContainerEngine().inspect(ipa)
        let plan = try SigningEngine().plan(report, team: "ABCDE12345", existing: [:])
        let app = try ContainerEngine().unpack(ipa, report: report, into: folder.appendingPathComponent("stage"))
        let prepared = try SigningEngine().prepare(app: app, report: report, plan: plan)
        XCTAssertEqual(prepared.removed, ["PlugIns/W.appex/_CodeSignature", "_CodeSignature", "embedded.mobileprovision"])
        let info = { (path: String) in
            try PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent(path)), format: nil) as! [String: Any]
        }
        XCTAssertEqual(try info("Info.plist")["CFBundleIdentifier"] as? String, "org.example.a.ABCDE12345")
        XCTAssertEqual(try info("PlugIns/W.appex/Info.plist")["CFBundleIdentifier"] as? String, "org.example.a.ABCDE12345.widget")
        XCTAssertEqual(try info("Info.plist")["CFBundleExecutable"] as? String, "A")  // nothing else changed
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: app.appendingPathComponent("A").path))
        XCTAssertFalse(FileManager.default.isExecutableFile(atPath: app.appendingPathComponent("Info.plist").path))
        // Preparing twice is refused: the parts no longer have their original identifiers.
        XCTAssertThrowsError(try SigningEngine().prepare(app: app, report: report, plan: plan))
        // A plan for another package is refused.
        var other = plan
        other.removeLast()
        XCTAssertThrowsError(try SigningEngine().prepare(app: app, report: report, plan: other))
    }

    func testUnsafePackagesAreNotUnpacked() throws {
        let base = Array(appWithExtension.prefix(2))
        for (extra, why) in [(("Payload/A.app/../../escape", Data("x".utf8), UInt32(0o100644)), "a .. path"),
                             (("Payload/A.app/link", Data("/etc".utf8), UInt32(0o120777)), "a link"),
                             (("Payload/A.app/info.plist", Data("x".utf8), UInt32(0o100644)), "a case collision")] {
            let ipa = try package(base + [extra])
            let target = folder.appendingPathComponent(UUID().uuidString)
            // Inspection may already refuse it; if not, unpacking must.
            if let report = try? ContainerEngine().inspect(ipa) {
                XCTAssertThrowsError(try ContainerEngine().unpack(ipa, report: report, into: target), why)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().appendingPathComponent("escape").path), why)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), why)
        }
    }

    func testAPackageChangedAfterInspectionIsRefused() throws {
        let ipa = try package(appWithExtension)
        let report = try ContainerEngine().inspect(ipa)
        let changed = TestZip.make((appWithExtension + [("Payload/A.app/new", Data("x".utf8), 0o100644)]).map { (name: $0.0, data: $0.1, mode: $0.2) })
        try changed.write(to: ipa)
        XCTAssertThrowsError(try ContainerEngine().unpack(ipa, report: report, into: folder.appendingPathComponent("stage")))
    }

    func testSentinelIsPreparedForAnyTeam() throws {
        let build = Process()
        let out = folder.appendingPathComponent("sentinel")
        build.executableURL = URL(fileURLWithPath: "/bin/bash")
        build.arguments = [URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                            .appendingPathComponent("Fixtures/Sentinel/build.sh").path, out.path]
        build.standardOutput = FileHandle.nullDevice
        try build.run()
        build.waitUntilExit()
        try XCTSkipIf(build.terminationStatus != 0, "the iOS SDK isn't available to build Sentinel")
        let ipa = out.appendingPathComponent("Sentinel.ipa")
        let report = try ContainerEngine().inspect(ipa)
        let plan = try SigningEngine().plan(report, team: "ABCDE12345", existing: [:])
        let app = try ContainerEngine().unpack(ipa, report: report, into: folder.appendingPathComponent("stage"))
        let prepared = try SigningEngine().prepare(app: app, report: report, plan: plan)
        XCTAssertEqual(prepared.parts.map(\.installedIdentifier), ["org.continuum.next.sentinel.ABCDE12345"])
        XCTAssertEqual(prepared.removed, [])
    }
}
