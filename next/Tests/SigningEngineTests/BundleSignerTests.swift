#if os(macOS)
import ContinuumCore
import ContinuumPackage
@testable import ContainerEngine
@testable import SigningEngine
import CryptoKit
import Foundation
import Security
import XCTest

/// Signs throwaway test programs with a throwaway, self-made test certificate (not an Apple certificate, so nothing
/// it signs can be installed), then checks the result with Continuum's reader, Apple's CMS decoder and codesign's
/// read-only verification. Owner-approved for this Mac only; off unless CONTINUUM_ALLOW_TEST_CERTIFICATE=1.
/// The certificate and key are made fresh in a temporary folder, the key is loaded into memory only (never the
/// keychain), and everything is deleted afterwards.
final class BundleSignerTests: XCTestCase {
    var folder: URL!
    var key: BundleSigner.Key!
    let team = "ABCDE12345"
    let signerName = "Continuum Next Test Signer - Not Apple"

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CONTINUUM_ALLOW_TEST_CERTIFICATE"] == "1",
                          "test-certificate signing is off (owner approval needed; set CONTINUUM_ALLOW_TEST_CERTIFICATE=1)")
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("continuum-signer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try run("/usr/bin/openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "key.pem", "-out", "cert.pem", "-days", "1",
                                     "-subj", "/CN=\(signerName)/OU=\(team)",
                                     "-addext", "keyUsage=critical,digitalSignature", "-addext", "extendedKeyUsage=critical,codeSigning",
                                     "-addext", "basicConstraints=critical,CA:false"])
        try run("/usr/bin/openssl", ["x509", "-in", "cert.pem", "-outform", "DER", "-out", "cert.der"])
        try run("/usr/bin/openssl", ["rsa", "-in", "key.pem", "-outform", "DER", "-out", "key.der"])
        let certificate = try Data(contentsOf: folder.appendingPathComponent("cert.der"))
        var error: Unmanaged<CFError>?
        guard let secKey = SecKeyCreateWithData(try Data(contentsOf: folder.appendingPathComponent("key.der")) as CFData,
                                                [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary, &error) else {
            throw error!.takeRetainedValue()
        }
        for file in ["key.pem", "key.der"] { try FileManager.default.removeItem(at: folder.appendingPathComponent(file)) }  // the key is in memory only now
        key = BundleSigner.Key(certificates: [certificate], certificateName: signerName, team: team) { data in
            var error: Unmanaged<CFError>?
            guard let signature = SecKeyCreateSignature(secKey, .rsaSignatureMessagePKCS1v15SHA256, data as CFData, &error) else { throw error!.takeRetainedValue() }
            return signature as Data
        }
    }

    override func tearDownWithError() throws { if let folder { try? FileManager.default.removeItem(at: folder) } }

    @discardableResult
    func run(_ program: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }

    /// Apple's CMS decoder: the signature over `content` verifies (trust isn't evaluated: the certificate is self-made).
    func cmsVerifies(_ cms: Data, content: Data) -> Bool {
        var decoder: CMSDecoder?
        guard CMSDecoderCreate(&decoder) == errSecSuccess, let decoder else { return false }
        let body = cms.dropFirst(8)
        guard body.withUnsafeBytes({ CMSDecoderUpdateMessage(decoder, $0.baseAddress!, body.count) }) == errSecSuccess,
              CMSDecoderSetDetachedContent(decoder, content as CFData) == errSecSuccess,
              CMSDecoderFinalizeMessage(decoder) == errSecSuccess else { return false }
        var status = CMSSignerStatus.unsigned
        guard CMSDecoderCopySignerStatus(decoder, 0, SecPolicyCreateBasicX509(), false, &status, nil, nil) == errSecSuccess else { return false }
        return status == .valid
    }

    /// A throwaway bundle: an iPhone program, a framework library and an extension program, plus resources.
    func makeBundle(base: String? = nil) throws -> URL {
        let app = folder.appendingPathComponent("Payload/Test.app")
        let manager = FileManager.default
        for dir in ["Frameworks/T.framework", "PlugIns/E.appex", "en.lproj"] {
            try manager.createDirectory(at: app.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try "int main(void) { return 0; }\n".write(to: folder.appendingPathComponent("m.c"), atomically: true, encoding: .utf8)
        try "int t(void) { return 1; }\n".write(to: folder.appendingPathComponent("t.c"), atomically: true, encoding: .utf8)
        let clang = ["/usr/bin/xcrun", "--sdk", "iphoneos", "clang", "-arch", "arm64", "-mios-version-min=17.0"]
        for (out, extra) in [("Payload/Test.app/Test", ["m.c"]), ("Payload/Test.app/PlugIns/E.appex/E", ["m.c"]),
                             ("Payload/Test.app/Frameworks/T.framework/T", ["-dynamiclib", "-install_name", "@rpath/T.framework/T", "t.c"])] {
            let result = try run(clang[0], Array(clang.dropFirst()) + extra + ["-o", out])
            XCTAssertEqual(result.status, 0, result.output)
        }
        func info(_ at: String, _ identifier: String, _ executable: String, _ type: String) throws {
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": identifier, "CFBundleExecutable": executable,
                                                                  "CFBundlePackageType": type, "CFBundleShortVersionString": "1.0"],
                                               format: .xml, options: 0).write(to: app.appendingPathComponent(at))
        }
        let base = base ?? "org.example.test.\(team)"
        try info("Info.plist", base, "Test", "APPL")
        try info("PlugIns/E.appex/Info.plist", base + ".e", "E", "XPC!")
        try info("Frameworks/T.framework/Info.plist", "org.example.t", "T", "FMWK")
        try Data("a resource".utf8).write(to: app.appendingPathComponent("resource.txt"))
        try Data("\"k\" = \"v\";".utf8).write(to: app.appendingPathComponent("en.lproj/Localizable.strings"))
        return app
    }

    func entitlements(_ identifier: String) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["application-identifier": "\(team).\(identifier)",
                                                              "com.apple.developer.team-identifier": team, "get-task-allow": true,
                                                              "keychain-access-groups": ["\(team).\(identifier)"]], format: .xml, options: 0)
    }

    func testTheCheckUsedOnTheIPhoneAgreesWithApplesDecoder() throws {
        let directory = Data("a CodeDirectory stand-in".utf8)
        let cms = try CMSSignature.build(directories: [directory], certificates: key.certificates, signingTime: Date(), sign: key.sign)
        let certificate = key.certificates[0]
        XCTAssertTrue(cmsVerifies(cms, content: directory))
        XCTAssertTrue(SigningEngine.signatureVerifies(cms, content: directory, certificate: certificate))
        XCTAssertFalse(SigningEngine.signatureVerifies(cms, content: directory + Data([0]), certificate: certificate), "another content")
        XCTAssertFalse(SigningEngine.signatureVerifies(cms, content: directory, certificate: certificate + Data([0])), "another certificate")
        // A changed byte in the signature itself (it's the last thing in the envelope).
        var damaged = cms
        damaged[damaged.index(before: damaged.endIndex)] ^= 0x01
        XCTAssertFalse(cmsVerifies(damaged, content: directory))
        XCTAssertFalse(SigningEngine.signatureVerifies(damaged, content: directory, certificate: certificate), "a damaged signature")
        XCTAssertFalse(SigningEngine.signatureVerifies(Data(), content: directory, certificate: certificate))
    }

    func testTheCMSSignatureVerifiesWithApplesDecoder() throws {
        let directory = Data("a CodeDirectory stand-in".utf8)
        let cms = try CMSSignature.build(directories: [directory], certificates: key.certificates, signingTime: Date(), sign: key.sign)
        XCTAssertTrue(cmsVerifies(cms, content: directory))
        XCTAssertFalse(cmsVerifies(cms, content: directory + Data([0])), "another content doesn't verify")
        try cms.dropFirst(8).write(to: folder.appendingPathComponent("cms.der"))
        try directory.write(to: folder.appendingPathComponent("content.bin"))
        let openssl = try run("/usr/bin/openssl", ["cms", "-verify", "-binary", "-inform", "DER", "-in", "cms.der", "-content", "content.bin",
                                                   "-noverify", "-out", "/dev/null"])
        XCTAssertEqual(openssl.status, 0, openssl.output)
    }

    func testABundleIsSignedInsideOutAndChecksThreeWays() throws {
        let app = try makeBundle()
        let appID = "org.example.test.\(team)"
        let cdhashes = try BundleSigner.sign(bundle: app, entitlements: ["": try entitlements(appID),
                                                                          "PlugIns/E.appex": try entitlements(appID + ".e")], key: key)
        XCTAssertEqual(Set(cdhashes.keys), ["", "PlugIns/E.appex", "Frameworks/T.framework"])

        // 1. Continuum's reader: every hash, and the seal, of every part; and each CMS over its directory.
        for (path, program) in [("", "Test"), ("PlugIns/E.appex", "E"), ("Frameworks/T.framework", "T")] {
            let bundle = path.isEmpty ? app : app.appendingPathComponent(path)
            let data = try Data(contentsOf: bundle.appendingPathComponent(program))
            let signature = try CodeSignature(slice: data)
            let findings = signature.check(slice: data, infoPlist: try Data(contentsOf: bundle.appendingPathComponent("Info.plist")),
                                           codeResources: try Data(contentsOf: bundle.appendingPathComponent("_CodeSignature/CodeResources")))
            XCTAssertTrue(findings.ok, "\(path): \(findings.problems)")
            XCTAssertEqual(signature.directories.first?.teamIdentifier, team)
            XCTAssertEqual(CMSSignature.cdhash(signature.directories[0].blob), cdhashes[path])
            XCTAssertTrue(cmsVerifies(signature.blobs[0x10000]!, content: signature.directories[0].blob), path)
        }

        // 2. codesign reads it back (display only): identifier, team, authority and the same CodeDirectory hash.
        let shown = try run("/usr/bin/codesign", ["-d", "-vvv", app.path])
        XCTAssertTrue(shown.output.contains("Identifier=\(appID)"), shown.output)
        XCTAssertTrue(shown.output.contains("TeamIdentifier=\(team)"), shown.output)
        XCTAssertTrue(shown.output.contains("Authority=\(signerName)"), shown.output)
        XCTAssertTrue(shown.output.contains("CDHash=" + cdhashes[""]!.map { String(format: "%02x", $0) }.joined()), shown.output)

        // 3. codesign's verification (read-only): the structure, hashes and seals pass; only trust can fail, since
        //    the certificate isn't Apple's.
        let verified = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-vvvv", app.path])
        print("CODESIGN VERIFY:", verified.status, verified.output)
        // Everything on disk checks; the one refusal is the designated requirement, which asks for an Apple-issued
        // certificate that a self-made one can't be.
        XCTAssertTrue(verified.output.contains("valid on disk"), verified.output)
        XCTAssertTrue(verified.output.contains("does not satisfy its designated Requirement"), verified.output)
        XCTAssertFalse(verified.output.contains("invalid signature") || verified.output.contains("sealed resource")
                       || verified.output.contains("not signed") || verified.output.contains("nested code"), verified.output)

        // A changed resource is caught by both.
        try Data("changed".utf8).write(to: app.appendingPathComponent("resource.txt"))
        let data = try Data(contentsOf: app.appendingPathComponent("Test"))
        // The seal itself is unchanged, so our check of the program still passes; the seal no longer matches the file.
        let seal = try PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("_CodeSignature/CodeResources")),
                                                              format: nil) as! [String: [String: Any]]
        let sealed = (seal["files2"]!["resource.txt"] as? [String: Any])?["hash2"] as? Data
        XCTAssertNotEqual(sealed, Data(SHA256.hash(data: Data("changed".utf8))))
        XCTAssertNoThrow(try CodeSignature(slice: data))
        let changed = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-vvvv", app.path])
        print("CODESIGN VERIFY AFTER CHANGE:", changed.status, changed.output)
        XCTAssertNotEqual(changed.status, 0)
        XCTAssertTrue(changed.output.contains("file modified: ") && changed.output.contains("resource.txt"), changed.output)
    }

    /// The Signing engine end to end: a package inspected, planned, unpacked, prepared, signed with the test
    /// certificate and matching test profiles, read back, packed, and the signed package inspected again.
    func testTheSigningEngineSignsAPackageEndToEnd() throws {
        let app = try makeBundle(base: "org.example.test")
        XCTAssertEqual(try run("/usr/bin/zip", ["-q", "-r", "-X", "source.ipa", "Payload"]).status, 0)
        let source = folder.appendingPathComponent("source.ipa")
        try FileManager.default.removeItem(at: app.deletingLastPathComponent())
        let report = try ContainerEngine().inspect(source)
        let plan = try SigningEngine().plan(report, team: team, existing: [:])
        XCTAssertEqual(plan.map(\.installedIdentifier), ["org.example.test.\(team)", "org.example.test.\(team).e"])
        let unpacked = try ContainerEngine().unpack(source, report: report, into: folder.appendingPathComponent("stage"))
        let prepared = try SigningEngine().prepare(app: unpacked, report: report, plan: plan)
        func profile(_ identifier: String) throws -> Profile {
            let plist: [String: Any] = ["UUID": UUID().uuidString, "TeamIdentifier": [team], "CreationDate": Date(timeIntervalSinceNow: -60),
                                        "ExpirationDate": Date(timeIntervalSinceNow: 7 * 86400), "ProvisionedDevices": ["device-1"],
                                        "DeveloperCertificates": key.certificates,
                                        "Entitlements": ["application-identifier": "\(team).\(identifier)", "com.apple.developer.team-identifier": team,
                                                         "get-task-allow": true, "keychain-access-groups": ["\(team).*"]]]
            return try Profile(plist: PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0),
                               file: Data("test profile for \(identifier)".utf8))
        }
        let profiles = try Dictionary(uniqueKeysWithValues: plan.map { ($0.installedIdentifier, try profile($0.installedIdentifier)) })
        let signed = try SigningEngine().sign(prepared, report: report, key: key, profiles: profiles, device: "device-1")
        XCTAssertEqual(signed.compactMap(\.profile?.team), [team, team])
        let package = try SigningEngine().pack(prepared, parts: signed, into: folder.appendingPathComponent("signed.ipa"))
        XCTAssertNotEqual(package.digest, report.digest, "the signed package is a new package")
        let again = try ContainerEngine().inspect(package.package)
        XCTAssertEqual(again.parts.filter { $0.kind != .framework }.map(\.identifier), plan.map(\.installedIdentifier))
        XCTAssertTrue(again.parts.allSatisfy(\.signed), "\(again.parts)")
        let verified = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-vvvv", prepared.app.path])
        XCTAssertTrue(verified.output.contains("valid on disk"), verified.output)

        // Read back as signed by another certificate, it's refused.
        XCTAssertNoThrow(try SigningEngine().verifySigned(app: prepared.app, report: report, parts: signed, profiles: profiles,
                                                          certificate: key.certificates[0]))
        XCTAssertThrowsError(try SigningEngine().verifySigned(app: prepared.app, report: report, parts: signed, profiles: profiles,
                                                              certificate: Data("another certificate".utf8)))
        // Changing a signed file after signing is caught by the engine's own read-back.
        try Data("changed".utf8).write(to: prepared.app.appendingPathComponent("resource.txt"))
        XCTAssertThrowsError(try SigningEngine().verifySigned(app: prepared.app, report: report, parts: signed, profiles: profiles,
                                                              certificate: key.certificates[0]))
    }

    /// An ordinary app (Sentinel built as a normal program, for the simulator) prepared for hosting with a key: its
    /// program is converted and the app signed again, and codesign finds it valid on disk. With
    /// CONTINUUM_CONVERTED_OUT=/absolute/new/file.ipa the prepared app is also packed there, for a simulator run.
    func testAnOrdinaryAppIsConvertedAndSignedForHosting() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Sentinel")
        let app = folder.appendingPathComponent("Payload/Sentinel.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let sdk = try run("/usr/bin/xcrun", ["--sdk", "iphonesimulator", "--show-sdk-path"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(try run("/usr/bin/xcrun", ["--sdk", "iphonesimulator", "swiftc", "-parse-as-library", "-O", "-target", "arm64-apple-ios16.0-simulator",
                                                  "-sdk", sdk, source.appendingPathComponent("SentinelApp.swift").path, "-o", app.appendingPathComponent("Sentinel").path]).status, 0)
        let template = try String(contentsOf: source.appendingPathComponent("Info.plist"), encoding: .utf8)
        try Data(template.replacingOccurrences(of: "@IDENTIFIER@", with: "org.continuum.next.sentinel.converted").utf8)
            .write(to: app.appendingPathComponent("Info.plist"))
        XCTAssertEqual(try run("/usr/bin/zip", ["-q", "-r", "-X", "ordinary.ipa", "Payload"]).status, 0)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Payload"))
        let package = folder.appendingPathComponent("ordinary.ipa")
        let report = try ContainerEngine().inspect(package)
        let store = HostedStore(root: folder.appendingPathComponent("root"), keychain: MemoryKeychain())

        // Without a key it's refused; with one it's converted and signed.
        XCTAssertThrowsError(try store.prepare(package, report: report, id: UUID()))
        let hosted = try store.prepare(package, report: report, id: UUID(), key: key)
        let program = try Data(contentsOf: store.bundle(hosted).appendingPathComponent("Sentinel"))
        XCTAssertTrue(ProgramConverter.isLibrary(program))
        XCTAssertNotNil(ProgramConverter.entryOffset(program))
        let signature = try CodeSignature(slice: program)
        XCTAssertTrue(signature.check(slice: program, infoPlist: try Data(contentsOf: store.bundle(hosted).appendingPathComponent("Info.plist")),
                                      codeResources: try Data(contentsOf: store.bundle(hosted).appendingPathComponent("_CodeSignature/CodeResources"))).ok)
        let verified = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-vvvv", store.bundle(hosted).path])
        XCTAssertTrue(verified.output.contains("valid on disk"), verified.output)

        // The Mac step does the same from a package: converted, signed, packed and read back.
        let output = folder.appendingPathComponent("prepared.ipa")
        let prepared = try HostedPackaging.prepare(package, into: output, key: key, work: folder.appendingPathComponent("work"))
        XCTAssertEqual(prepared.app.identifier, "org.continuum.next.sentinel.converted")
        XCTAssertNotEqual(prepared.digest, report.digest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("work").path), "its work folder is removed")
        let again = HostedStore(root: folder.appendingPathComponent("root2"), keychain: MemoryKeychain())
        XCTAssertNoThrow(try again.prepare(output, report: prepared, id: UUID()), "the prepared package is hosted without a key")
        XCTAssertThrowsError(try HostedPackaging.prepare(package, into: output, key: key, work: folder.appendingPathComponent("work2")), "an existing output")

        if let out = ProcessInfo.processInfo.environment["CONTINUUM_CONVERTED_OUT"] {
            let zip = Process()
            zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zip.currentDirectoryURL = store.bundle(hosted).deletingLastPathComponent().deletingLastPathComponent()
            zip.arguments = ["-q", "-r", "-X", out, "Payload"]
            try zip.run(); zip.waitUntilExit()
            XCTAssertEqual(zip.terminationStatus, 0)
        }
    }
}
#endif

/// A keychain stand-in for the store: remembers which slots were wiped, never touches the real keychain.
final class MemoryKeychain: HostedKeychainAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var log = [Int]()
    let usable: Bool
    init(usable: Bool = true) { self.usable = usable }
    func wipe(slot: Int) -> Bool { lock.lock(); log.append(slot); lock.unlock(); return usable }
    var wiped: [Int] { lock.lock(); defer { lock.unlock() }; return log }
}
