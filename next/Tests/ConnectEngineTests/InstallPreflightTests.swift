import ContinuumCore
import ConnectEngine
import Foundation
import XCTest

final class InstallPreflightTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1000)
    private let digest = PackageDigest(size: 3, sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

    private func plan(transport: DeviceRecord.Transport? = .usb, serial: String = "ab") -> InstallPlan {
        let team = "TEST", identifier = "org.continuum.sentinel"
        let identity = SigningIdentityRef(team: team, certificateSerial: "ab",
                                          expiresAt: now.addingTimeInterval(1000), keyReference: "fixture")
        let profile = ProfileMetadata(uuid: "fixture-profile", team: team, applicationIdentifier: team + "." + identifier,
                                      expiresAt: now.addingTimeInterval(500), certificateSerials: [serial],
                                      deviceCount: 1, entitlementKeys: [])
        let part = PlannedPart(path: "", originalIdentifier: identifier, installedIdentifier: identifier, profile: profile)
        return InstallPlan(app: UUID(), source: .init(size: 2, sha256: String(repeating: "a", count: 64)),
                           device: .init("fixture"), mode: .native, identity: identity, parts: [part],
                           replacesExisting: false, transport: transport, signedPackage: digest)
    }

    func testExactArtifactAndEarliestPlannedExpiry() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("abc".utf8).write(to: url)
        let expected = plan(transport: .network)
        let summary = try InstallPreflight.check(expected, package: url, now: now)
        XCTAssertEqual(summary.planID, expected.id)
        XCTAssertEqual(summary.transport, .network)
        XCTAssertEqual(summary.artifact, digest)
        XCTAssertEqual(summary.plannedExpiry, now.addingTimeInterval(500))
        try Data("abd".utf8).write(to: url)
        XCTAssertThrowsError(try InstallPreflight.check(expected, package: url, now: now))
    }

    func testRouteProfileAndDigestRequired() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("abc".utf8).write(to: url)
        XCTAssertThrowsError(try InstallPreflight.check(plan(transport: nil), package: url, now: now))
        XCTAssertThrowsError(try InstallPreflight.check(plan(serial: "wrong"), package: url, now: now))
        var missingDigest = plan()
        missingDigest.signedPackage = nil
        XCTAssertThrowsError(try InstallPreflight.check(missingDigest, package: url, now: now))
    }
}
