import ContinuumCore
import ConnectEngine
import XCTest

final class CoreDeviceInventoryTests: XCTestCase {
    private func entry(_ id: String, transport: String, platform: String = "iOS",
                       pairing: String = "paired", tunnel: String = "connected") -> [String: Any] {
        [
            "identifier": id,
            "hardwareProperties": ["platform": platform],
            "deviceProperties": ["name": "Fixture", "osVersionNumber": "27.3"],
            "connectionProperties": ["transportType": transport, "pairingState": pairing, "tunnelState": tunnel]
        ]
    }

    private func report(_ entries: [[String: Any]], version: Int = 5, outcome: String = "success",
                        command: String = "devicectl.list.devices") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "info": ["jsonVersion": version, "outcome": outcome, "commandType": command],
            "result": ["devices": entries]
        ])
    }

    func testOnlyPairedConnectedPhysicalRoutes() throws {
        let usb = UUID().uuidString, wifi = UUID().uuidString, offline = UUID().uuidString, unpaired = UUID().uuidString
        let bytes = try report([
            entry(usb, transport: "wired"),
            entry(wifi, transport: "localNetwork"),
            entry(offline, transport: "localNetwork", tunnel: "disconnected"),
            entry(unpaired, transport: "wired", pairing: "unpaired"),
            entry(UUID().uuidString, transport: "sameMachine"),
            entry(UUID().uuidString, transport: "wired", platform: "watchOS")
        ])
        let records = try CoreDeviceInventoryReport.parse(bytes)
        XCTAssertEqual(records.count, 4)
        XCTAssertEqual(records.first { $0.id.value == usb }?.transports, [.usb])
        XCTAssertEqual(records.first { $0.id.value == wifi }?.transports, [.network])
        XCTAssertEqual(records.first { $0.id.value == offline }?.transports, [])
        XCTAssertEqual(records.first { $0.id.value == unpaired }?.transports, [])
    }

    func testDuplicateAndUnsupportedLayoutRefused() throws {
        let id = UUID().uuidString
        XCTAssertThrowsError(try CoreDeviceInventoryReport.parse(report([entry(id, transport: "wired"),
                                                                         entry(id, transport: "localNetwork")])))
        XCTAssertThrowsError(try CoreDeviceInventoryReport.parse(report([["identifier": id, "properties": [:]]])))
    }

    func testUnknownReportOrFailureIsNotEmptyInventory() throws {
        XCTAssertThrowsError(try CoreDeviceInventoryReport.parse(report([], version: 999)))
        XCTAssertThrowsError(try CoreDeviceInventoryReport.parse(report([], outcome: "failed")))
        XCTAssertThrowsError(try CoreDeviceInventoryReport.parse(report([], command: "other")))
        XCTAssertThrowsError(try CoreDeviceInventoryReport.parse(Data("not JSON".utf8)))
        XCTAssertEqual(try CoreDeviceInventoryReport.parse(report([], version: 2)), [])
    }

    func testUnknownRouteNotPromoted() throws {
        let records = try CoreDeviceInventoryReport.parse(report([entry(UUID().uuidString, transport: "future")]))
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].transports, [])
    }
}
