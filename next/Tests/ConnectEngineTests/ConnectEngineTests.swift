import ContinuumCore
import ConnectEngine
import XCTest

private struct FixtureInventory: DeviceInventory {
    let records: [DeviceRecord]
    func devices() async throws -> [DeviceRecord] { records }
}

final class ConnectEngineTests: XCTestCase {
    func testExactRouteOnly() async throws {
        let device = DeviceRecord(id: .init("fixture"), name: "Fixture", osVersion: "test", transports: [.usb])
        let engine = ConnectEngine(inventory: FixtureInventory(records: [device]))
        let selected = try await engine.selectRoute(device: device.id, transport: .usb)
        XCTAssertEqual(selected, device)
        do {
            _ = try await engine.selectRoute(device: device.id, transport: .network)
            XCTFail("Must not fall back to USB")
        } catch let error as EngineError {
            XCTAssertEqual(error.kind, .transport)
        }
    }

    func testAmbiguousInventoryRejected() async throws {
        let device = DeviceRecord(id: .init("fixture"), name: "Fixture", osVersion: "test", transports: [.usb])
        let engine = ConnectEngine(inventory: FixtureInventory(records: [device, device]))
        do {
            _ = try await engine.devices()
            XCTFail("Ambiguous inventory accepted")
        } catch let error as EngineError {
            XCTAssertEqual(error.kind, .device)
        }
    }

    func testInstallIsNotPretended() async throws {
        let engine = ConnectEngine(inventory: FixtureInventory(records: []))
        let plan = InstallPlan(app: UUID(), source: .init(size: 1, sha256: String(repeating: "a", count: 64)),
                               device: .init("fixture"), mode: .native, identity: nil, parts: [], replacesExisting: false)
        do {
            _ = try await engine.install(plan, signedPackage: URL(fileURLWithPath: "/unused"))
            XCTFail("Unqualified installation returned a receipt")
        } catch let error as EngineError {
            XCTAssertEqual(error.kind, .unsupported)
            XCTAssertFalse(error.changedSomething)
        }
    }
}
