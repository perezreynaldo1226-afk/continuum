import XCTest
@testable import ContinuumCore

final class ContractTests: XCTestCase {
    func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: try JSONEncoder().encode(value))
    }

    func testContractsRoundTripAndCarryTheirVersion() throws {
        let device = DeviceRecord(id: .init("device-ref-1"), name: "iPhone", osVersion: "27.3.1", transports: [.usb, .network])
        let app = AppRecord(name: "Sentinel", bundleIdentifier: "org.continuum.next.sentinel", version: "1.0",
                            source: PackageDigest(size: 10, sha256: String(repeating: "a", count: 64)), mode: .native,
                            installations: [Installation(device: device.id, installedIdentifier: "org.continuum.next.sentinel.ABCDE12345",
                                                         team: "ABCDE12345", installedAt: Date(timeIntervalSince1970: 1),
                                                         expiresAt: Date(timeIntervalSince1970: 604_801), data: .nativeContainer)])
        let identity = SigningIdentityRef(team: "ABCDE12345", certificateSerial: "0a1b", expiresAt: Date(timeIntervalSince1970: 2),
                                          keyReference: "keychain:continuum.signing")
        let plan = InstallPlan(app: app.id, source: app.source, device: device.id, mode: .native, identity: identity,
                               parts: [PlannedPart(path: "", originalIdentifier: app.bundleIdentifier,
                                                   installedIdentifier: app.installations[0].installedIdentifier, profile: nil)],
                               replacesExisting: true)
        XCTAssertEqual(try roundTrip(device), device)
        XCTAssertEqual(try roundTrip(app), app)
        XCTAssertEqual(try roundTrip(plan), plan)
        XCTAssertEqual(try roundTrip(RenewalJob(app: app.id, device: device.id, due: Date(timeIntervalSince1970: 3),
                                                lastError: EngineError(.renewal, .profile, "expired"))).state, .scheduled)
        XCTAssertEqual(app.schema, ContractVersion.current)
        XCTAssertEqual(plan.schema, ContractVersion.current)
        // Hosted data lives in a folder; native data in the app's own container.
        XCTAssertEqual(try roundTrip(Installation(device: device.id, installedIdentifier: "x.y", team: nil, installedAt: Date(timeIntervalSince1970: 1),
                                                  expiresAt: nil, data: .hosted(folder: "Apps/1"))).data, .hosted(folder: "Apps/1"))
    }

    func testAnIdentityIsOnlyAReference() throws {
        let identity = SigningIdentityRef(team: "ABCDE12345", certificateSerial: "0a1b", expiresAt: Date(), keyReference: "keychain:x")
        let json = String(decoding: try JSONEncoder().encode(identity), as: UTF8.self)
        XCTAssertEqual(Set((try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]).keys),
                       ["team", "certificateSerial", "expiresAt", "keyReference"])
    }
}
