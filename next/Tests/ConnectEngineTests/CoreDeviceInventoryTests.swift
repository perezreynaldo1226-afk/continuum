import ContinuumCore
@testable import ConnectEngine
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

    // Synthetic fixtures: the modern dictionary keys are documented/probed in v5.
    // Actual v6 report layout still requires a local Mac read-only qualification.
    func testVersionSixLegacyAndModernReports() throws {
        let id = UUID().uuidString, udid = "00008030-001234567890001E"
        var old = entry(id, transport: "wired")
        old["hardwareProperties"] = ["platform": "iOS", "reality": "physical", "udid": udid]
        let device = DeviceRecord.ID(id)
        let modern: [String: Any] = [
            "identifier": id,
            "properties": [
                "hardware": ["platform": "iOS", "reality": "physical", "udid": udid],
                "connection": ["transportType": "wired", "pairingState": "paired", "state": "connected"],
                "state": ["name": "Fixture"],
                "software": ["osVersionNumber": ["stringValue": "27.3"]]
            ]
        ]
        for fixture in [old, modern] {
            let bytes = try report([fixture], version: 6)
            let records = try CoreDeviceInventoryReport.parse(bytes)
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(records.first?.id, device)
            XCTAssertEqual(records.first?.name, "Fixture")
            XCTAssertEqual(records.first?.osVersion, "27.3")
            XCTAssertEqual(records.first?.transports, [.usb])
            XCTAssertEqual(try CoreDeviceInventoryReport.matchProfileTarget(bytes, device: device,
                transport: .usb, profileDevices: [udid]).id, device)
            XCTAssertThrowsError(try CoreDeviceInventoryReport.matchProfileTarget(bytes, device: device,
                transport: .network, profileDevices: [udid]))
            XCTAssertThrowsError(try CoreDeviceInventoryReport.matchProfileTarget(bytes, device: device,
                transport: .usb, profileDevices: ["00000000-0000000000000000"]))
            XCTAssertThrowsError(try CoreDeviceInventoryReport.parse(report([fixture, fixture], version: 6)))
        }
        let unknown: [String: Any] = ["identifier": id, "properties": ["unrecognized": [:]]]
        XCTAssertThrowsError(try CoreDeviceInventoryReport.parse(report([unknown], version: 6)))
        XCTAssertThrowsError(try CoreDeviceInventoryReport.parse(report([entry(id, transport: "wired")], version: 6)))
        XCTAssertThrowsError(try CoreDeviceInventoryReport.parse(report([modern], version: 7)))
        var unpaired = modern
        var properties = try XCTUnwrap(modern["properties"] as? [String: Any])
        properties["connection"] = ["transportType": "localNetwork", "pairingState": "paired", "state": "connected"]
        unpaired["properties"] = properties
        XCTAssertEqual(try CoreDeviceInventoryReport.parse(report([unpaired], version: 6)).first?.transports, [.network])
        XCTAssertEqual(try CoreDeviceInventoryReport.matchProfileTarget(report([unpaired], version: 6), device: device,
            transport: .network, profileDevices: [udid]).id, device)
        properties["connection"] = ["transportType": "wired", "state": "connected"]
        unpaired["properties"] = properties
        XCTAssertEqual(try CoreDeviceInventoryReport.parse(report([unpaired], version: 6)).first?.transports, [])
        properties["hardware"] = ["platform": "iOS", "reality": "simulated"]
        unpaired["properties"] = properties
        XCTAssertEqual(try CoreDeviceInventoryReport.parse(report([unpaired], version: 6)), [])
    }

    #if os(macOS)
    func testMissingDevicectlDiagnosticOnlyMatchesKnownToolFailure() {
        XCTAssertTrue(MacCoreDeviceInventory.deviceToolMissing(Data("xcrun: error: unable to find utility \"devicectl\", not a developer tool or in PATH".utf8)))
        XCTAssertFalse(MacCoreDeviceInventory.deviceToolMissing(Data("device query failed".utf8)))
    }
    #endif

    func testUnknownRouteNotPromoted() throws {
        let records = try CoreDeviceInventoryReport.parse(report([entry(UUID().uuidString, transport: "future")]))
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].transports, [])
    }

    func testProfileTargetRequiresPhysicalUDIDAndExactRoute() throws {
        let id = UUID().uuidString, udid = "00008030-001234567890001E"
        var target = entry(id, transport: "wired")
        target["hardwareProperties"] = ["platform": "iOS", "reality": "physical", "udid": udid]
        let bytes = try report([target])
        let selected = DeviceRecord.ID(id)
        XCTAssertEqual(try CoreDeviceInventoryReport.matchProfileTarget(bytes, device: selected, transport: .usb,
                                                                         profileDevices: [udid.lowercased()]).id, selected)
        XCTAssertThrowsError(try CoreDeviceInventoryReport.matchProfileTarget(bytes, device: selected, transport: .network,
                                                                              profileDevices: [udid]))
        XCTAssertThrowsError(try CoreDeviceInventoryReport.matchProfileTarget(bytes, device: selected, transport: .usb,
                                                                              profileDevices: ["00000000-0000000000000000"]))
        var duplicate = target
        duplicate["identifier"] = UUID().uuidString
        XCTAssertThrowsError(try CoreDeviceInventoryReport.matchProfileTarget(report([target, duplicate]), device: selected,
                                                                              transport: .usb, profileDevices: [udid]))
        target["hardwareProperties"] = ["platform": "iOS", "reality": "simulated", "udid": udid]
        XCTAssertThrowsError(try CoreDeviceInventoryReport.matchProfileTarget(report([target]), device: selected,
                                                                              transport: .usb, profileDevices: [udid]))
    }

    func testFirstProfileDeviceRequiresUniquePhysicalUSBHardware() throws {
        let id = UUID().uuidString, udid = "00008030-001234567890001E"
        let device = DeviceRecord.ID(id)
        var target = entry(id, transport: "wired")
        target["hardwareProperties"] = ["platform": "iOS", "reality": "physical", "udid": udid]
        XCTAssertEqual(try CoreDeviceInventoryReport.provisioningDevice(report([target]), device: device), udid)
        var duplicate = target; duplicate["identifier"] = UUID().uuidString
        XCTAssertThrowsError(try CoreDeviceInventoryReport.provisioningDevice(report([target, duplicate]), device: device))
        target["connectionProperties"] = ["transportType": "localNetwork", "pairingState": "paired", "tunnelState": "connected"]
        XCTAssertThrowsError(try CoreDeviceInventoryReport.provisioningDevice(report([target]), device: device))
        target = entry(id, transport: "wired")
        target["hardwareProperties"] = ["platform": "iOS", "reality": "physical", "udid": "---"]
        XCTAssertThrowsError(try CoreDeviceInventoryReport.provisioningDevice(report([target]), device: device))
    }

    func testFilteredAppInventoryMatchesExactDeviceAndApp() throws {
        let id = UUID().uuidString, bundle = "org.continuum.next.sentinel.TEAM"
        let device = DeviceRecord.ID(id)
        func appReport(_ apps: [[String: Any]], target: String? = nil, matching: String? = nil,
                       outcome: String = "success", version: Int = 5) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "info": ["commandType": "devicectl.device.info.apps", "jsonVersion": version, "outcome": outcome],
                "result": ["deviceIdentifier": target ?? id, "matchingBundleIdentifier": matching ?? bundle,
                           "removableAppsIncluded": true, "apps": apps]
            ])
        }
        let app: [String: Any] = ["bundleIdentifier": bundle, "version": "1.0", "bundleVersion": "1", "builtByDeveloper": true]
        XCTAssertNil(try DeviceAppInventoryReport.parse(appReport([]), device: device, identifier: bundle))
        XCTAssertNil(try DeviceAppInventoryReport.parse(appReport([], version: 6), device: device, identifier: bundle))
        XCTAssertEqual(try DeviceAppInventoryReport.parse(appReport([app], version: 6), device: device, identifier: bundle)?.version, "1.0")
        XCTAssertThrowsError(try DeviceAppInventoryReport.parse(appReport([], matching: "other", version: 6), device: device, identifier: bundle))
        XCTAssertThrowsError(try DeviceAppInventoryReport.parse(appReport([], version: 7), device: device, identifier: bundle))
        let readback = try DeviceAppInventoryReport.parse(appReport([app]), device: device, identifier: bundle)
        XCTAssertEqual(readback?.identifier, bundle)
        XCTAssertEqual(readback?.version, "1.0")
        XCTAssertThrowsError(try DeviceAppInventoryReport.parse(appReport([app, app]), device: device, identifier: bundle))
        XCTAssertThrowsError(try DeviceAppInventoryReport.parse(appReport([], target: UUID().uuidString), device: device, identifier: bundle))
        XCTAssertThrowsError(try DeviceAppInventoryReport.parse(appReport([], matching: "other"), device: device, identifier: bundle))
        XCTAssertThrowsError(try DeviceAppInventoryReport.parse(appReport([], outcome: "failure"), device: device, identifier: bundle))
        XCTAssertThrowsError(try DeviceAppInventoryReport.parse(appReport([["bundleIdentifier": "other"]]), device: device, identifier: bundle))
    }
}
