import ContinuumCore
import XCTest
@testable import ContainerEngine

final class ContainerEngineTests: XCTestCase {
    static let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    static let fixtures = here.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")

    var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("continuum-next-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    /// Sentinel, built from source for this test (unsigned).
    func sentinel(_ identifier: String = "org.continuum.next.sentinel") throws -> URL {
        let out = folder.appendingPathComponent("sentinel-" + UUID().uuidString)
        let build = Process()
        build.executableURL = URL(fileURLWithPath: "/bin/bash")
        build.arguments = [Self.fixtures.appendingPathComponent("Sentinel/build.sh").path, out.path, identifier]
        build.standardOutput = FileHandle.nullDevice
        try build.run()
        build.waitUntilExit()
        try XCTSkipIf(build.terminationStatus != 0, "the iOS SDK isn't available to build Sentinel")
        return out.appendingPathComponent("Sentinel.ipa")
    }

    /// A package made of these files, as a plain ZIP.
    func zip(_ files: [String: Data]) throws -> URL {
        let stage = folder.appendingPathComponent("stage-" + UUID().uuidString)
        for (name, data) in files {
            let url = stage.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        let out = folder.appendingPathComponent(UUID().uuidString + ".ipa")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = stage
        zip.arguments = ["-qr", "-X", out.path, "."]
        try zip.run()
        zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)
        return out
    }

    func info(_ identifier: String, executable: String? = "App") -> Data {
        var info: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": "1.0", "MinimumOSVersion": "16.0"]
        if let executable { info["CFBundleExecutable"] = executable }
        return try! PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    }

    /// A minimal arm64 Mach-O header with the given load commands.
    func machO(_ commands: [Data] = []) -> Data {
        var data = Data()
        func put(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        put(0xFEED_FACF); put(0x0100_000C); put(0); put(2)
        put(UInt32(commands.count)); put(UInt32(commands.reduce(0) { $0 + $1.count })); put(0); put(0)
        commands.forEach { data.append($0) }
        return data
    }

    func encryptionCommand(cryptid: UInt32) -> Data {
        var data = Data()
        for value in [UInt32(0x2C), 24, 0, 0, cryptid, 0] { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }

    // MARK: Tests

    func testSentinelIsReadWhole() throws {
        let ipa = try sentinel()
        let report = try ContainerEngine().inspect(ipa)
        XCTAssertEqual(report.name, "Sentinel")
        XCTAssertEqual(report.appFolder, "Sentinel.app")
        XCTAssertEqual(report.parts.count, 1)
        XCTAssertEqual(report.app.identifier, "org.continuum.next.sentinel")
        XCTAssertEqual(report.app.executable, "Sentinel")
        XCTAssertEqual(report.app.minimumOS, "16.0")
        XCTAssertEqual(report.app.architectures, ["arm64"])
        XCTAssertFalse(report.app.encrypted)
        XCTAssertEqual(report.digest.size, try Data(contentsOf: ipa).count)
        let assessment = ContainerEngine().assess(report)
        XCTAssertNoThrow(try assessment[.native]!.get())
        XCTAssertNoThrow(try assessment[.hosted]!.get())
    }

    func testADamagedPackageIsRefused() throws {
        var bytes = try Data(contentsOf: try sentinel())
        // Change one byte in the middle of the program's data.
        bytes[bytes.count / 3] ^= 0xFF
        let damaged = folder.appendingPathComponent("damaged.ipa")
        try bytes.write(to: damaged)
        XCTAssertThrowsError(try ContainerEngine().inspect(damaged)) { error in
            XCTAssertEqual((error as? EngineError)?.kind, .invalidPackage)
        }
    }

    func testPackagesThatArentOneAppAreRefused() throws {
        let two = try zip(["Payload/A.app/Info.plist": info("a.b"), "Payload/A.app/App": machO(),
                           "Payload/B.app/Info.plist": info("c.d"), "Payload/B.app/App": machO()])
        XCTAssertThrowsError(try ContainerEngine().inspect(two))
        let none = try zip(["Other/A.app/Info.plist": info("a.b")])
        XCTAssertThrowsError(try ContainerEngine().inspect(none))
        // Something outside the app is noted by inspection (the shared reader's rule) and refused by unpacking.
        let outside = try zip(["Payload/A.app/Info.plist": info("a.b"), "Payload/A.app/App": machO(), "extra.txt": Data("x".utf8)])
        let outsideReport = try ContainerEngine().inspect(outside)
        XCTAssertTrue(outsideReport.notes.contains { $0.contains("outside the app") })
        XCTAssertThrowsError(try ContainerEngine().unpack(outside, report: outsideReport, into: folder.appendingPathComponent("outside")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("outside").path))
        let noProgram = try zip(["Payload/A.app/Info.plist": info("a.b")])
        XCTAssertThrowsError(try ContainerEngine().inspect(noProgram))
        let notAProgram = try zip(["Payload/A.app/Info.plist": info("a.b"), "Payload/A.app/App": Data("not a program".utf8)])
        XCTAssertThrowsError(try ContainerEngine().inspect(notAProgram))
        let notAFile = folder.appendingPathComponent("not.ipa")
        try Data("not a zip".utf8).write(to: notAFile)
        XCTAssertThrowsError(try ContainerEngine().inspect(notAFile))
    }

    func testAppleServicesItUsesAreListedAsHostedLimits() throws {
        func part(_ kind: PackageReport.Part.Kind, _ keys: [String]) -> PackageReport.Part {
            .init(kind: kind, path: kind == .app ? "" : "Frameworks/F.framework", identifier: "a.b", executable: "App", version: nil,
                  minimumOS: nil, architectures: ["arm64"], encrypted: false, signed: true, entitlementKeys: keys)
        }
        let digest = PackageDigest(size: 1, sha256: String(repeating: "0", count: 64))
        let app = PackageReport(digest: digest, appFolder: "A.app", name: "A", parts: [
            part(.app, ["application-identifier", "aps-environment", "com.apple.developer.icloud-services",
                        "com.apple.developer.ubiquity-kvstore-identifier", "com.apple.developer.applesignin", "keychain-access-groups"]),
            // A framework's own claims aren't the app's.
            part(.framework, ["com.apple.developer.healthkit"]),
        ], notes: [])
        XCTAssertEqual(ContainerEngine.hostedLimits(app), ["Push notifications won't arrive.", "iCloud sync won't work.",
                                                           "Sign in with Apple won't work; use another way to sign in."])
        XCTAssertNoThrow(try ContainerEngine().assess(app)[.hosted]!.get(), "limits don't stop it running")
    }

    func testEncryptedAndExtensionsAreAssessed() throws {
        let encrypted = try zip(["Payload/A.app/Info.plist": info("a.b"), "Payload/A.app/App": machO([encryptionCommand(cryptid: 1)])])
        let report = try ContainerEngine().inspect(encrypted)
        XCTAssertTrue(report.app.encrypted)
        let assessment = ContainerEngine().assess(report)
        XCTAssertThrowsError(try assessment[.native]!.get())
        XCTAssertThrowsError(try assessment[.hosted]!.get())

        let decrypted = try zip(["Payload/A.app/Info.plist": info("a.b"), "Payload/A.app/App": machO([encryptionCommand(cryptid: 0)]),
                                 "Payload/A.app/PlugIns/Share.appex/Info.plist": info("a.b.share", executable: "Share"),
                                 "Payload/A.app/PlugIns/Share.appex/Share": machO()])
        let withExtension = try ContainerEngine().inspect(decrypted)
        XCTAssertFalse(withExtension.app.encrypted)
        XCTAssertEqual(withExtension.parts.map(\.path), ["", "PlugIns/Share.appex"])
        let second = ContainerEngine().assess(withExtension)
        XCTAssertNoThrow(try second[.native]!.get())
        // It can run inside Continuum; its extension is one of its limits there.
        XCTAssertNoThrow(try second[.hosted]!.get())
        XCTAssertEqual(ContainerEngine.hostedLimits(withExtension),
                       ["Its widgets, share options, keyboards and other extensions (Share) won't appear."])
        XCTAssertEqual(ContainerEngine.hostedLimits(report), [])

        let misnamed = try zip(["Payload/A.app/Info.plist": info("a.b"), "Payload/A.app/App": machO(),
                                "Payload/A.app/PlugIns/X.appex/Info.plist": info("other.x", executable: "X"),
                                "Payload/A.app/PlugIns/X.appex/X": machO()])
        // An extension not named under its app is refused (the shared reader's rule).
        XCTAssertThrowsError(try ContainerEngine().inspect(misnamed))
    }

    /// A real package, when given (never in the repository): CONTINUUM_TEST_IPA=path [CONTINUUM_TEST_SHA256=hex]
    func testARealPackage() throws {
        guard let path = ProcessInfo.processInfo.environment["CONTINUUM_TEST_IPA"] else { throw XCTSkip("no real package given") }
        let report = try ContainerEngine().inspect(URL(fileURLWithPath: path))
        if let sha = ProcessInfo.processInfo.environment["CONTINUUM_TEST_SHA256"] { XCTAssertEqual(report.digest.sha256, sha) }
        for part in report.parts {
            print("PART", part.kind.rawValue, part.path.isEmpty ? "(app)" : part.path, part.identifier, part.architectures,
                  part.signed ? "signed" : "unsigned", part.entitlementKeys.count, "entitlement keys")
        }
        print("NOTES", report.notes)
        print("ASSESS", ContainerEngine().assess(report).mapValues { (try? $0.get()) != nil })
    }
}
