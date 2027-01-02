import ContinuumCore
import CryptoKit
import XCTest
@testable import ContainerEngine
@testable import SigningEngine

final class RecordingTool: Tool, @unchecked Sendable {
    var calls: [[String]] = []
    func run(_ program: String, _ arguments: [String]) throws -> (status: Int32, output: Data) {
        calls.append([program] + arguments)
        return (0, Data())
    }
    func packPayload(from root: URL, into package: URL) throws -> (status: Int32, output: Data) {
        calls.append(["/usr/bin/zip", root.path, package.path])
        return (0, Data())
    }
}

final class SignerTests: XCTestCase {
    let team = "ABCDE12345"
    let certificate = Data("not a real certificate".utf8)
    var identity: String { Insecure.SHA1.hash(data: certificate).map { String(format: "%02X", $0) }.joined() }
    var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("continuum-next-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    func profile(_ identifier: String, team: String? = nil, certificates: [Data]? = nil, extra: [String: Any] = [:]) throws -> Profile {
        let team = team ?? self.team
        var entitlements: [String: Any] = ["application-identifier": "\(team).\(identifier)", "com.apple.developer.team-identifier": team,
                                           "get-task-allow": true, "keychain-access-groups": ["\(team).*"]]
        entitlements.merge(extra) { $1 }
        let plist: [String: Any] = ["UUID": UUID().uuidString, "TeamIdentifier": [team], "ExpirationDate": Date(timeIntervalSinceNow: 7 * 86400),
                                    "CreationDate": Date(timeIntervalSinceNow: -60),
                                    "Entitlements": entitlements, "DeveloperCertificates": certificates ?? [certificate],
                                    "ProvisionedDevices": ["device-1"]]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        return try Profile(plist: data, file: Data("profile for \(identifier)".utf8))
    }

    func testEntitlementsAreTheProfilesWithAnExactIdentifier() throws {
        XCTAssertThrowsError(try profile("*").entitlements(for: "org.example.a.\(team)"), "wildcard profiles aren't used")
        XCTAssertThrowsError(try profile("org.example.*").entitlements(for: "org.example.a"))
        let signed = try profile("org.example.a.\(team)").entitlements(for: "org.example.a.\(team)")
        XCTAssertEqual(signed["application-identifier"], .string("\(team).org.example.a.\(team)"))
        XCTAssertEqual(signed["get-task-allow"], .bool(true))
        XCTAssertEqual(signed["keychain-access-groups"], .array([.string("\(team).*")]))
        let exact = try profile("org.example.a")
        XCTAssertNoThrow(try exact.entitlements(for: "org.example.a"))
        XCTAssertThrowsError(try exact.entitlements(for: "org.example.b"))
        XCTAssertThrowsError(try exact.entitlements(for: "org.example.a.more"))
        XCTAssertEqual(exact.metadata.deviceCount, 1)
        XCTAssertEqual(exact.metadata.team, team)
    }

    func testProfilesWithoutTheRequiredFieldsAreRefused() throws {
        func make(_ edit: (inout [String: Any]) -> Void) throws -> Profile {
            var plist: [String: Any] = ["UUID": "u", "TeamIdentifier": [team], "ExpirationDate": Date(timeIntervalSinceNow: 86400),
                                        "CreationDate": Date(timeIntervalSinceNow: -60), "ProvisionedDevices": ["device-1"],
                                        "Entitlements": ["application-identifier": "\(team).a.b", "com.apple.developer.team-identifier": team],
                                        "DeveloperCertificates": [certificate]]
            edit(&plist)
            return try Profile(plist: PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0), file: Data())
        }
        XCTAssertNoThrow(try make { _ in })
        XCTAssertThrowsError(try make { $0["TeamIdentifier"] = [self.team, "ZZZZZ00000"] })
        XCTAssertThrowsError(try make { $0["Entitlements"] = ["application-identifier": "ZZZZZ00000.a.b"] })
        XCTAssertThrowsError(try make { $0["DeveloperCertificates"] = [Data]() })
        XCTAssertThrowsError(try make { $0.removeValue(forKey: "ExpirationDate") })
        // The shared reader's rules: listed devices only, created before it expires, the team named in its entitlements.
        XCTAssertThrowsError(try make { $0["ProvisionsAllDevices"] = true }) {
            XCTAssertTrue(($0 as? EngineError)?.message.contains("all devices") == true, "\($0)")
        }
        XCTAssertThrowsError(try make { $0.removeValue(forKey: "ProvisionedDevices") })
        XCTAssertThrowsError(try make { $0["CreationDate"] = Date(timeIntervalSinceNow: 2 * 86400) })
        XCTAssertThrowsError(try make { $0["Entitlements"] = ["application-identifier": "\(self.team).a.b"] })
        XCTAssertThrowsError(try make { $0["Entitlements"] = ["application-identifier": "\(self.team).a.b", "com.apple.developer.team-identifier": "ZZZZZ00000"] })
    }

    /// Prepares the two-part test package from PrepareTests.
    func prepared() throws -> (PreparedBundle, PackageReport) {
        let prepare = PrepareTests()
        prepare.folder = folder
        let ipa = try prepare.package(prepare.appWithExtension)
        let report = try ContainerEngine().inspect(ipa)
        let plan = try SigningEngine().plan(report, team: team, existing: [:])
        let app = try ContainerEngine().unpack(ipa, report: report, into: folder.appendingPathComponent("stage"))
        return (try SigningEngine().prepare(app: app, report: report, plan: plan), report)
    }

    func testPartsAreSignedInsideOutAndNothingIsTrustedUntilReadBack() throws {
        let (bundle, report) = try prepared()
        let profiles = ["org.example.a.\(team)": try profile("org.example.a.\(team)"),
                        "org.example.a.\(team).widget": try profile("org.example.a.\(team).widget")]
        let tool = RecordingTool()
        // The fake codesign "succeeds" but signs nothing, so reading the result back must refuse it.
        XCTAssertThrowsError(try SigningEngine().sign(bundle, report: report, identity: identity, profiles: profiles,
                                                      device: "device-1", into: folder.appendingPathComponent("out.ipa"), tool: tool)) { error in
            XCTAssertTrue((error as? EngineError)?.message.contains("no entitlements in its signature") == true, "\(error)")
        }
        let signs = tool.calls.filter { $0.contains("--sign") }
        XCTAssertEqual(signs.map { URL(fileURLWithPath: $0.last!).lastPathComponent }, ["W.appex", "A.app"])
        XCTAssertTrue(signs.allSatisfy { $0.contains("--entitlements") && $0.contains(identity) })
        XCTAssertTrue(tool.calls.contains { $0.contains("--verify") && $0.contains("--strict") })
        XCTAssertFalse(tool.calls.contains { $0.first == "/usr/bin/zip" }, "nothing is packed before it checks out")
        // Each part carries its own profile.
        XCTAssertEqual(try Data(contentsOf: bundle.app.appendingPathComponent("PlugIns/W.appex/embedded.mobileprovision")),
                       profiles["org.example.a.\(team).widget"]!.data)
        let entitlements = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: URL(fileURLWithPath: signs[0][signs[0].firstIndex(of: "--entitlements")! + 1])), format: nil) as! [String: Any]
        XCTAssertEqual(entitlements["application-identifier"] as? String, "\(team).org.example.a.\(team).widget")
    }

    // Unsigned synthetic fixture, no certificate or real signing command.
    func testZipPackingReadsBackWithStrictContainerReader() throws {
        let (bundle, _) = try prepared()
        let output = folder.appendingPathComponent("packed fixture.ipa")
        let packed = try SigningEngine().pack(bundle, parts: bundle.parts, into: output)
        let reread = try ContainerEngine().inspect(output)
        XCTAssertEqual(reread.digest, packed.digest)
        XCTAssertEqual(reread.parts.filter { $0.kind != .framework }.map(\.identifier),
                       bundle.parts.map(\.installedIdentifier))
        let before = try Data(contentsOf: output)
        XCTAssertThrowsError(try SigningEngine().pack(bundle, parts: bundle.parts, into: output))
        XCTAssertEqual(try Data(contentsOf: output), before)
    }

    func testSigningIsRefusedBeforeAnythingRuns() throws {
        let (bundle, report) = try prepared()
        let app = try profile("org.example.a.\(team)"), widget = try profile("org.example.a.\(team).widget")
        let both = ["org.example.a.\(team)": app, "org.example.a.\(team).widget": widget]
        let cases: [(String, [String: Profile], String, TimeInterval, String)] = [
            ("not a hash", both, "device-1", 0, "certificate hash"),
            (identity, ["org.example.a.\(team)": app], "device-1", 0, "No profile"),
            (identity, ["org.example.a.\(team)": app, "org.example.a.\(team).widget": try profile("org.example.other")], "device-1", 0, "appIdentifier"),
            (identity, ["org.example.a.\(team)": app,
                        "org.example.a.\(team).widget": try profile("org.example.a.\(team).widget", certificates: [Data("other".utf8)])], "device-1", 0, "certificate"),
            (identity, ["org.example.a.\(team)": app,
                        "org.example.a.\(team).widget": try profile("org.example.a.\(team).widget", team: "ZZZZZ00000")], "device-1", 0, "2 teams"),
            (identity, both, "device-2", 0, "device"),
            (identity, both, "device-1", 8 * 86400, "validity"),
            (String(repeating: "A", count: 40), both, "device-1", 0, "No profile allows this certificate"),
        ]
        for (index, (identity, profiles, device, validity, why)) in cases.enumerated() {
            let tool = RecordingTool()
            XCTAssertThrowsError(try SigningEngine().sign(bundle, report: report, identity: identity, profiles: profiles,
                                                          device: device, minimumValidity: validity,
                                                          into: folder.appendingPathComponent("out-\(index).ipa"), tool: tool)) { error in
                XCTAssertTrue((error as? EngineError)?.message.contains(why) == true, "\(why): \(error)")
            }
            XCTAssertTrue(tool.calls.isEmpty, "\(why): nothing runs")
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("stage/signing").path), "\(why): nothing is written")
            XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.app.appendingPathComponent("embedded.mobileprovision").path), why)
        }
    }
}

extension SignerTests {
    /// An arm64 program whose signature holds only this entitlements blob (enough for reading back; not a real signature).
    func program(entitlements: [String: Any]) throws -> Data {
        let xml = try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0)
        func be(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
        func le(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        let blob = be(0xFADE_7171) + be(UInt32(8 + xml.count)) + xml
        // A minimal SHA-256 CodeDirectory (version 0x20400, no hashes), so the structure reader accepts the signature.
        let identifier = Data("org.example.test\0".utf8)
        var directory = be(0xFADE_0C02) + be(UInt32(88 + identifier.count)) + be(0x20400) + be(0)
        directory += be(UInt32(88 + identifier.count)) + be(88) + be(0) + be(0) + be(0)   // hashOffset, identOffset, special, code, codeLimit
        directory += Data([32, 2, 0, 12]) + be(0) + be(0) + be(0) + be(0) + be(0) + Data(repeating: 0, count: 28)
        directory += identifier
        let superBlob = be(0xFADE_0CC0) + be(UInt32(28 + directory.count + blob.count)) + be(2)
            + be(0) + be(28) + be(5) + be(UInt32(28 + directory.count)) + directory + blob
        let offset = UInt32(32 + 16)
        var out = Data()
        for v: UInt32 in [0xFEED_FACF, 0x0100_000C, 0, 2, 1, 16, 0, 0] { out += le(v) }
        out += le(0x1D) + le(16) + le(offset) + le(UInt32(superBlob.count))
        return out + superBlob
    }

    func testSignedEntitlementsMustBeExactlyTheProfiles() throws {
        let (bundle, _) = try prepared()
        let profiles = ["org.example.a.\(team)": try profile("org.example.a.\(team)"),
                        "org.example.a.\(team).widget": try profile("org.example.a.\(team).widget")]
        for part in bundle.parts {
            let folder = part.path.isEmpty ? bundle.app : bundle.app.appendingPathComponent(part.path)
            try profiles[part.installedIdentifier]!.data.write(to: folder.appendingPathComponent("embedded.mobileprovision"))
        }
        func write(_ part: PlannedPart, _ edit: (inout [String: Any]) -> Void = { _ in }) throws {
            var entitlements = try profiles[part.installedIdentifier]!.entitlements(for: part.installedIdentifier).mapValues(\.object)
            edit(&entitlements)
            let folder = part.path.isEmpty ? bundle.app : bundle.app.appendingPathComponent(part.path)
            try program(entitlements: entitlements).write(to: folder.appendingPathComponent(part.path.isEmpty ? "A" : "W"))
        }
        let planned = bundle.parts.map { PlannedPart(path: $0.path, originalIdentifier: $0.originalIdentifier,
                                                      installedIdentifier: $0.installedIdentifier, profile: profiles[$0.installedIdentifier]!.metadata) }
        for part in planned { try write(part) }
        XCTAssertNoThrow(try SigningEngine().verifySigned(app: bundle.app, parts: planned, profiles: profiles, tool: RecordingTool()))
        // One extra entitlement on the extension, or a wrong application identifier on the app, is refused.
        try write(planned[1]) { $0["com.apple.security.application-groups"] = ["group.other"] }
        XCTAssertThrowsError(try SigningEngine().verifySigned(app: bundle.app, parts: planned, profiles: profiles, tool: RecordingTool()))
        try write(planned[1])
        try write(planned[0]) { $0["application-identifier"] = "\(self.team).org.example.a" }
        XCTAssertThrowsError(try SigningEngine().verifySigned(app: bundle.app, parts: planned, profiles: profiles, tool: RecordingTool()))
        try write(planned[0])
        // A part carrying the other part's profile is refused.
        try profiles["org.example.a.\(team)"]!.data.write(to: bundle.app.appendingPathComponent("PlugIns/W.appex/embedded.mobileprovision"))
        XCTAssertThrowsError(try SigningEngine().verifySigned(app: bundle.app, parts: planned, profiles: profiles, tool: RecordingTool()))
    }
}

extension SignerTests {
    func testContinuumBootstrapRequiresCMSEnvelope() throws {
        #if os(macOS)
        let raw = try PropertyListSerialization.data(fromPropertyList: ["UUID": "not-an-envelope"], format: .xml, options: 0)
        XCTAssertThrowsError(try Profile.decodeContinuumBootstrap(raw))
        XCTAssertThrowsError(try Profile.decodeContinuumBootstrap(Data()))
        #endif
    }

    func testContinuumPolicyNarrowsWildcardToExactlySeventeenGroups() throws {
        let identifier = "org.continuum.next." + team
        let part = PlannedPart(path: "", originalIdentifier: "org.continuum.next", installedIdentifier: identifier, profile: nil)
        let groups = try SigningEntitlementPolicy.continuumGroups(team: team)
        XCTAssertEqual(groups.count, 17)
        XCTAssertEqual(groups.first, team + ".org.continuum.next")
        XCTAssertEqual(groups.last, team + ".org.continuum.next.hosted.16")
        let p = try profile(identifier, extra: ["aps-environment": "development"])
        let actual = try SigningEntitlementPolicy.continuumHostedRoot.entitlements(profile: p, part: part)
        XCTAssertEqual(actual["keychain-access-groups"], .array(groups.map { .string($0) }))
        XCTAssertNil(actual["aps-environment"])
        XCTAssertEqual(actual.count, 4)
        XCTAssertNoThrow(try SigningEntitlementPolicy.continuumHostedRoot.entitlements(profile: profile(identifier, extra: ["keychain-access-groups": groups]), part: part))
        for grant in [Array(groups.dropLast()), ["*"], ["OTHER12345.*"], [team + ".org.continuum.next.*"], [team + ".*", team + ".*"]] {
            XCTAssertThrowsError(try SigningEntitlementPolicy.continuumHostedRoot.entitlements(
                profile: profile(identifier, extra: ["keychain-access-groups": grant]), part: part))
        }
        XCTAssertThrowsError(try SigningEntitlementPolicy.continuumHostedRoot.validate(parts: [part, part]))
        XCTAssertThrowsError(try SigningEntitlementPolicy.continuumHostedRoot.entitlements(profile: profile(identifier, extra: ["get-task-allow": false]), part: part))
        XCTAssertEqual(try SigningEntitlementPolicy.profileDefaults.entitlements(profile: p, part: part)["keychain-access-groups"], .array([.string(team + ".*")]))
    }

    func testContinuumSignedReadbackRefusesMissingExtraOrWildcardGroups() throws {
        let app = folder.appendingPathComponent("Continuum.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        let identifier = "org.continuum.next." + team
        let p = try profile(identifier)
        let part = PlannedPart(path: "", originalIdentifier: "org.continuum.next", installedIdentifier: identifier, profile: p.metadata)
        let expected = try SigningEntitlementPolicy.continuumHostedRoot.entitlements(profile: p, part: part)
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": identifier, "CFBundleExecutable": "Continuum"], format: .xml, options: 0)
        try info.write(to: app.appendingPathComponent("Info.plist"))
        try p.data.write(to: app.appendingPathComponent("embedded.mobileprovision"))
        let groups = try SigningEntitlementPolicy.continuumGroups(team: team)
        func check(_ groups: [String]) throws {
            var values = expected.mapValues(\.object)
            values["keychain-access-groups"] = groups
            try program(entitlements: values).write(to: app.appendingPathComponent("Continuum"))
            try SigningEngine().verifySigned(app: app, parts: [part], profiles: [identifier: p],
                tool: RecordingTool(), entitlementPolicy: .continuumHostedRoot)
        }
        XCTAssertNoThrow(try check(groups))
        XCTAssertThrowsError(try check(Array(groups.dropLast())))
        XCTAssertThrowsError(try check(groups + [team + ".other"]))
        XCTAssertThrowsError(try check([team + ".*"]))
        XCTAssertThrowsError(try check(Array(groups.reversed())))
    }
}
