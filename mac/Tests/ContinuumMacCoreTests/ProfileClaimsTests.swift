import CryptoKit
import XCTest
@testable import ContinuumMacCore

final class ProfileClaimsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let cert = Data("fake certificate fixture".utf8)
    private let ent: [String: Any] = [
        "application-identifier": "TEAM.example.app",
        "com.apple.developer.team-identifier": "TEAM",
        "com.apple.security.application-groups": ["group.example.app"],
        "keychain-access-groups": ["TEAM.example.app"],
        "get-task-allow": true
    ]

    private func plist(_ values: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
    }

    private func payload(_ edits: [String: Any] = [:]) throws -> Data {
        var p: [String: Any] = [
            "TeamIdentifier": ["TEAM"], "ProvisionedDevices": ["test-device"],
            "DeveloperCertificates": [cert],
            "CreationDate": now.addingTimeInterval(-10), "ExpirationDate": now.addingTimeInterval(3600),
            "Entitlements": ent
        ]
        for (k, v) in edits { p[k] = v }
        return try plist(p)
    }

    private func expectation(team: String = "TEAM", app: String = "TEAM.example.app", device: String = "test-device",
                             fingerprint: String? = nil, permissions: [String: Any]? = nil) throws -> ProfileExpectation {
        ProfileExpectation(team: team, applicationIdentifier: app, device: device,
                           certificateSHA256: fingerprint ?? SHA256.hash(data: cert).map { String(format: "%02x", $0) }.joined(),
                           requestedEntitlements: try plist(permissions ?? ent))
    }

    func testExactProfileClaimsMatchButAreNotTrust() throws {
        let c = try ProfileClaims.readDecodedPayload(payload())
        XCTAssertEqual(c.mismatches(for: try expectation(), now: now), [])
        XCTAssertEqual(c.expiration, now.addingTimeInterval(3600))
    }

    func testWrongDeviceCertificateTeamAndApp() throws {
        let c = try ProfileClaims.readDecodedPayload(payload())
        XCTAssertTrue(c.mismatches(for: try expectation(device: "other"), now: now).contains(.device))
        XCTAssertTrue(c.mismatches(for: try expectation(fingerprint: String(repeating: "0", count: 64)), now: now).contains(.certificate))
        XCTAssertTrue(c.mismatches(for: try expectation(team: "OTHER"), now: now).contains(.team))
        XCTAssertTrue(c.mismatches(for: try expectation(app: "TEAM.other"), now: now).contains(.appIdentifier))
    }

    func testValidityAndSafetyMargin() throws {
        let c = try ProfileClaims.readDecodedPayload(payload())
        XCTAssertEqual(c.mismatches(for: try expectation(), now: now, minimumValidity: 3600), [.validity])
        XCTAssertEqual(c.mismatches(for: try expectation(), now: now.addingTimeInterval(-11)), [.validity])
        XCTAssertEqual(c.mismatches(for: try expectation(), now: now.addingTimeInterval(3601)), [.validity])
        XCTAssertEqual(c.mismatches(for: try expectation(), now: now, minimumValidity: -1), [.validity])
    }

    func testPermissionsCannotBeExpandedOrSilentlyStripped() throws {
        let c = try ProfileClaims.readDecodedPayload(payload())
        for (key, value) in [
            ("com.apple.security.application-groups", ["group.other"] as Any),
            ("keychain-access-groups", ["TEAM.*"] as Any),
            ("get-task-allow", false as Any),
            ("get-task-allow", 1 as Any),
            ("unlisted-capability", true as Any)
        ] {
            var requested = ent
            requested[key] = value
            XCTAssertTrue(c.mismatches(for: try expectation(permissions: requested), now: now).contains(.entitlements))
        }
        var noIdentity = ent
        noIdentity.removeValue(forKey: "application-identifier")
        XCTAssertTrue(c.mismatches(for: try expectation(permissions: noIdentity), now: now).contains(.entitlements))
        var largerGrant = ent
        largerGrant["com.apple.security.application-groups"] = ["group.extra", "group.example.app"]
        let larger = try ProfileClaims.readDecodedPayload(payload(["Entitlements": largerGrant]))
        XCTAssertEqual(larger.mismatches(for: try expectation(), now: now), [])
    }

    func testWildcardAndUnlistedDeviceProfilesAreNotQualified() throws {
        var wildcard = ent
        wildcard["application-identifier"] = "TEAM.*"
        let c = try ProfileClaims.readDecodedPayload(payload(["Entitlements": wildcard]))
        XCTAssertTrue(c.mismatches(for: try expectation(), now: now).contains(.appIdentifier))
        XCTAssertThrowsError(try ProfileClaims.readDecodedPayload(payload(["ProvisionsAllDevices": true])))
        XCTAssertThrowsError(try ProfileClaims.readDecodedPayload(payload(["ProvisionedDevices": [] as [String]])))
        XCTAssertThrowsError(try ProfileClaims.readDecodedPayload(Data("not a plist".utf8)))
        XCTAssertThrowsError(try ProfileClaims.readDecodedPayload(payload(["DeveloperCertificates": [] as [Data]])))
    }

    func testDecoderIsBoundedAndUsesArgumentArray() throws {
        let u = URL(fileURLWithPath: "/private/staging/profile ; not a command.mobileprovision")
        let data = try payload()
        let c = try ProfileDecoder.claims(for: u) { command in
            XCTAssertEqual(command.executable.path, "/usr/bin/security")
            XCTAssertEqual(command.arguments, ["cms", "-D", "-i", u.path])
            XCTAssertEqual(command.timeout, 15)
            XCTAssertEqual(command.limit, 4 * 1024 * 1024)
            return .exited(status: 0, stdout: data, stderr: Data(), truncated: false)
        }
        XCTAssertEqual(c.mismatches(for: try expectation(), now: now), [])
        for result: ProcessOutcome in [.timedOut, .outputIncomplete(status: 0),
                                        .exited(status: 1, stdout: data, stderr: Data(), truncated: false),
                                        .exited(status: 0, stdout: data, stderr: Data(), truncated: true)] {
            XCTAssertThrowsError(try ProfileDecoder.claims(for: u) { _ in result }) {
                XCTAssertEqual($0 as? ProfileProblem, .decodeFailed)
            }
        }
    }
}
