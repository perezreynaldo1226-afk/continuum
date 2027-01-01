import XCTest
@testable import ContinuumMacCore

final class USBMuxProbeTests: XCTestCase {
    private let serial = "00008120-001234567890ABCD"
    private let other = "00008120-00ABCDEF12345678"

    private func row(_ serial: String, _ route: String, _ handle: UInt32) -> [String: Any] {
        ["MessageType": "Attached", "DeviceID": handle, "Properties": [
            "SerialNumber": serial, "ConnectionType": route, "DeviceID": handle,
            "DeviceName": "PRIVATE", "NetworkAddress": Data("PRIVATE".utf8)
        ]]
    }
    private func plist(_ rows: [[String: Any]]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["DeviceList": rows], format: .xml, options: 0)
    }
    func testOnlyListDevicesCommandAndBoundedHeader() throws {
        let tag: UInt32 = 123
        let wire = try USBMuxWire.request(tag: tag)
        let header = Data(wire.prefix(16))
        XCTAssertEqual(try USBMuxWire.payloadLength(header: header, tag: tag), wire.count - 16)
        let payload = try XCTUnwrap(PropertyListSerialization.propertyList(from: wire.dropFirst(16), format: nil) as? [String: Any])
        XCTAssertEqual(payload["MessageType"] as? String, "ListDevices")
        XCTAssertNil(payload["DeviceID"])
        XCTAssertNil(payload["PortNumber"])
        XCTAssertThrowsError(try USBMuxWire.payloadLength(header: header, tag: tag + 1))
        var malformed = header
        malformed[0] = 0; malformed[1] = 0; malformed[2] = 0; malformed[3] = 0x80
        XCTAssertThrowsError(try USBMuxWire.payloadLength(header: malformed, tag: tag))
        XCTAssertThrowsError(try USBMuxWire.payloadLength(header: Data(), tag: tag))
    }
    func testUSBAndNetworkCorrelateButNeverExposeSerialOrAddress() throws {
        let rows = [row(serial, "USB", 1), row(serial.lowercased().replacingOccurrences(of: "-", with: ""), "Network", 2),
                    row(other, "Network", 3)]
        let seen = try USBMuxWire.decode(payload: plist(rows), salt: "fixture")
        XCTAssertEqual(seen.count, 2)
        let both = try XCTUnwrap(seen.first { $0.usbCount == 1 })
        XCTAssertEqual(both.wirelessCount, 1)
        XCTAssertTrue(seen.allSatisfy { $0.reference.count == 64 })
        XCTAssertFalse(String(describing: seen).contains(serial))
        XCTAssertFalse(String(describing: seen).contains("PRIVATE"))
        XCTAssertNotEqual(seen, try USBMuxWire.decode(payload: plist(rows), salt: "another"))
    }
    func testDuplicateRouteIsCountedForAmbiguityAndDuplicateHandlesRejected() throws {
        let seen = try USBMuxWire.decode(payload: plist([row(serial, "USB", 1), row(serial, "USB", 2)]), salt: "fixture")
        XCTAssertEqual(seen.first?.usbCount, 2)
        XCTAssertThrowsError(try USBMuxWire.decode(payload: plist([row(serial, "USB", 1), row(other, "Network", 1)]), salt: "fixture"))
    }
    func testUnknownRouteInvalidSerialAndBadHandleFailClosed() throws {
        XCTAssertThrowsError(try USBMuxWire.decode(payload: plist([row(serial, "Bluetooth", 1)]), salt: "fixture"))
        XCTAssertThrowsError(try USBMuxWire.decode(payload: plist([row("not a device id", "USB", 1)]), salt: "fixture"))
        var bad = row(serial, "USB", 1); bad["DeviceID"] = true
        XCTAssertThrowsError(try USBMuxWire.decode(payload: plist([bad]), salt: "fixture"))
        XCTAssertEqual(try USBMuxWire.decode(payload: plist([]), salt: "fixture"), [])
    }
    // A real local daemon query on the hosted Mac, not on Rey's device.
    // An absent daemon is a distinct evidence gap, not a test-device failure.
    func testHostedReadOnlyRouteProbe() {
        guard ProcessInfo.processInfo.environment["CONTINUUM_CI_READ_MUX"] == "1" else { return }
        switch USBMuxProbe().list() {
        case .observed(let rows): print("USBMux read-only host probe: observed \(rows.count) pseudonymous device references")
        case .unavailable: print("USBMux read-only host probe: daemon unavailable")
        case .timedOut: print("USBMux read-only host probe: timeout")
        case .malformed: print("USBMux read-only host probe: unqualified response")
        }
    }
}
