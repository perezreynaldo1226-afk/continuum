#if os(macOS)
import ContinuumCore
import Foundation
import MacSigningAdapter
import SigningEngine
import XCTest

final class MacSigningAdapterTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000)
    private let fixtureHash = "a9993e364706816aba3e25717850c26c9cd0d89d"
    private let fixtureName = "Apple Development: Fixture"
    private let team = "ABCDE12345"
    private let bundle = "org.continuum.next.sentinel"

    // Exercise the real bounded packer with inert data, not an app or certificate.
    func testBoundedZipPackingUsesPayloadAndNoShell() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("continuum fixture " + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = root.appendingPathComponent("Payload/Fixture.app", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        let bytes = Data("fixture data".utf8)
        try bytes.write(to: payload.appendingPathComponent("content.txt"))
        let output = root.appendingPathComponent("packed fixture.ipa")
        let tool = MacBoundedSigningTool()
        XCTAssertEqual(try tool.packPayload(from: root, into: output).status, 0)
        let archive = try Data(contentsOf: output)
        XCTAssertEqual(Array(archive.prefix(4)), [0x50, 0x4b, 0x03, 0x04])
        XCTAssertGreaterThan(archive.count, 8)
        // Local header bit 3 indicates a data descriptor; it must be unset.
        XCTAssertEqual(archive.dropFirst(6).first.map { $0 & 0x08 }, 0)
        let read = Process()
        read.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        read.arguments = ["-p", output.path, "Payload/Fixture.app/content.txt"]
        let pipe = Pipe()
        read.standardOutput = pipe
        read.standardError = FileHandle.nullDevice
        try read.run()
        let content = pipe.fileHandleForReading.readDataToEndOfFile()
        read.waitUntilExit()
        XCTAssertEqual(read.terminationStatus, 0)
        XCTAssertEqual(content, bytes)
        XCTAssertThrowsError(try tool.run("/bin/sh", ["-c", "exit 0"]))
        XCTAssertThrowsError(try tool.run("/usr/bin/ditto", []))
    }

    func testLocalIdentityReportAndEmptyAreDistinctFromMalformed() throws {
        let one = Data("  1) \(fixtureHash.uppercased()) \"\(fixtureName)\"\n     1 valid identities found\n".utf8)
        XCTAssertEqual(try LocalSigningInventory.parse(one), [LocalSigningIdentity(fingerprint: fixtureHash, label: fixtureName)])
        XCTAssertEqual(try LocalSigningInventory.parse(Data("0 valid identities found\n".utf8)), [])
        XCTAssertThrowsError(try LocalSigningInventory.parse(Data("not a result".utf8)))
        XCTAssertThrowsError(try LocalSigningInventory.parse(Data("1 valid identities found".utf8)))
    }

    private func report() -> PackageReport {
        let part = PackageReport.Part(kind: .app, path: "", identifier: bundle, executable: "Sentinel",
                                      version: "1.0", minimumOS: "16.0", architectures: ["arm64"],
                                      encrypted: false, signed: false, entitlementKeys: [])
        return PackageReport(digest: PackageDigest(size: 3, sha256: String(repeating: "a", count: 64)),
                             appFolder: "Sentinel.app", name: "Sentinel", parts: [part], notes: [])
    }

    // Synthetic decoded claims only; no certificate or CMS signature is used.
    private func profile(identifier: String, expiry: Date) throws -> Profile {
        let root: [String: Any] = [
            "UUID": "fixture-profile", "TeamIdentifier": [team], "ExpirationDate": expiry,
            "CreationDate": now.addingTimeInterval(-60),
            "Entitlements": ["application-identifier": identifier, "com.apple.developer.team-identifier": team],
            "DeveloperCertificates": [Data("abc".utf8)], "ProvisionedDevices": ["fixture-device"]
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
        return try Profile(plist: plist, file: Data("fixture".utf8))
    }

    func testExactIdentifierAndFingerprintRequired() throws {
        let identity = LocalSigningIdentity(fingerprint: fixtureHash, label: fixtureName)
        let exact = team + "." + bundle + "." + team
        let p = try profile(identifier: exact, expiry: now.addingTimeInterval(500))
        let review = try MacSigningWorkflow.review(report: report(), identity: identity, profile: p, now: now)
        XCTAssertEqual(review.part.installedIdentifier, bundle + "." + team)
        let wrong = LocalSigningIdentity(fingerprint: String(repeating: "0", count: 40), label: fixtureName)
        XCTAssertThrowsError(try MacSigningWorkflow.review(report: report(), identity: wrong, profile: p, now: now))
        let wildcard = try profile(identifier: team + ".*", expiry: now.addingTimeInterval(500))
        XCTAssertThrowsError(try MacSigningWorkflow.review(report: report(), identity: identity, profile: wildcard, now: now))
        let expired = try profile(identifier: exact, expiry: now)
        XCTAssertThrowsError(try MacSigningWorkflow.review(report: report(), identity: identity, profile: expired, now: now))
    }
    func testPreparationRefusesChangedSourceWithoutChangingInput() throws {
        let identity = LocalSigningIdentity(fingerprint: fixtureHash, label: fixtureName)
        let p = try profile(identifier: team + "." + bundle + "." + team,
                            expiry: Date().addingTimeInterval(3600))
        let review = try MacSigningWorkflow.review(report: report(), identity: identity, profile: p)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Sentinel.ipa")
        let bytes = Data("changed".utf8)
        try bytes.write(to: source)
        XCTAssertThrowsError(try MacSigningWorkflow.prepare(source: source, review: review))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Sentinel.ipa"])
    }
}
#endif
