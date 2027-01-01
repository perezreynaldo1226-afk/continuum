import ContinuumCore
import Foundation

/// Parse the versioned output of Apple's devicectl list devices. This is discovery only:
/// CoreDevice identifiers and reported transport labels are not authenticated hardware/session evidence.
public enum CoreDeviceInventoryReport {
    public static let maximumBytes = 8 * 1024 * 1024

    private struct Envelope: Decodable {
        struct Info: Decodable {
            let commandType: String
            let jsonVersion: Int
            let outcome: String
        }
        struct Result: Decodable {
            let devices: [Entry]
        }
        struct Entry: Decodable {
            struct Hardware: Decodable {
                let platform: String?
                let reality: String?
                let udid: String?
            }
            struct Device: Decodable {
                let name: String?
                let osVersionNumber: String?
            }
            struct Connection: Decodable {
                let pairingState: String?
                let tunnelState: String?
                let transportType: String?
            }
            let identifier: String
            let hardwareProperties: Hardware?
            let deviceProperties: Device?
            let connectionProperties: Connection?
        }
        let info: Info
        let result: Result
    }

    public static func parse(_ bytes: Data) throws -> [DeviceRecord] {
        guard bytes.count <= maximumBytes else {
            throw EngineError(.connect, .transport, "Device report exceeds the size limit.")
        }
        let response: Envelope
        do {
            response = try JSONDecoder().decode(Envelope.self, from: bytes)
        } catch {
            throw EngineError(.connect, .transport, "Device discovery did not return a usable JSON report.")
        }
        guard response.info.commandType == "devicectl.list.devices",
              (2...5).contains(response.info.jsonVersion),
              response.info.outcome == "success" else {
            throw EngineError(.connect, .transport, "Device report command, version, or outcome is unsupported.")
        }
        var records: [DeviceRecord] = []
        var seen = Set<DeviceRecord.ID>()
        for entry in response.result.devices {
            // Xcode 27 version 5 still emits the older dictionaries by default, but
            // removes them with an explicit option. Refuse an unrecognized layout;
            // do not silently translate a new schema into "no devices".
            guard let hardware = entry.hardwareProperties,
                  let connection = entry.connectionProperties else {
                throw EngineError(.connect, .unsupported, "The device report layout is not yet supported.")
            }
            if connection.transportType == "sameMachine" || hardware.reality == "simulated" { continue }
            guard hardware.platform?.lowercased() == "ios" || hardware.platform?.lowercased() == "ipados" else { continue }
            guard let id = UUID(uuidString: entry.identifier) else {
                throw EngineError(.connect, .device, "A physical iOS device has an invalid CoreDevice identifier.")
            }
            let opaque = DeviceRecord.ID(id.uuidString)
            guard seen.insert(opaque).inserted else {
                throw EngineError(.connect, .device, "The device report contains duplicate physical device identifiers.")
            }
            guard let device = entry.deviceProperties else {
                throw EngineError(.connect, .unsupported, "The physical device report is missing device properties.")
            }
            let transport: DeviceRecord.Transport?
            switch connection.transportType {
            case "wired": transport = .usb
            case "localNetwork": transport = .network
            default: transport = nil
            }
            // Offline or unpaired records remain visible, with no selectable route.
            // A connected tunnel can be opened on demand by Xcode; the conservative
            // policy intentionally does not advertise an idle disconnected route.
            let available = connection.pairingState == "paired" && connection.tunnelState == "connected"
            let routes = available ? transport.map { [$0] } ?? [] : []
            records.append(DeviceRecord(id: opaque, name: device.name ?? "iOS device",
                                        osVersion: device.osVersionNumber ?? "Unknown", transports: routes))
        }
        return records.sorted { $0.id.value < $1.id.value }
    }

    /// Match the selected CoreDevice UUID to the profile's hardware UDID without returning
    /// raw device identifiers. A count of provisioned devices is not sufficient.
    /// This is a fresh CoreDevice metadata observation, not an attestation or route lock.
    public static func matchProfileTarget(_ bytes: Data, device: DeviceRecord.ID,
                                          transport: DeviceRecord.Transport, profileDevices: [String]) throws -> DeviceRecord {
        try matchedProfileTarget(bytes, device: device, transport: transport, profileDevices: profileDevices).record
    }

    /// The exact string from the selected provisioning profile, only for the shared signer.
    /// Never display or log it.
    static func signingProfileEntry(_ bytes: Data, device: DeviceRecord.ID,
                                    transport: DeviceRecord.Transport, profileDevices: [String]) throws -> String {
        try matchedProfileTarget(bytes, device: device, transport: transport, profileDevices: profileDevices).profileEntry
    }

    private static func matchedProfileTarget(_ bytes: Data, device: DeviceRecord.ID,
                                             transport: DeviceRecord.Transport, profileDevices: [String]) throws
        -> (record: DeviceRecord, profileEntry: String) {
        let records = try parse(bytes)
        guard transport == .usb || transport == .network,
              let record = records.first(where: { $0.id == device }),
              record.transports == [transport] else {
            throw EngineError(.connect, .transport, "The selected device or observed route is unavailable.")
        }
        let response = try JSONDecoder().decode(Envelope.self, from: bytes)
        guard let selected = response.result.devices.first(where: { UUID(uuidString: $0.identifier)?.uuidString == device.value }),
              selected.hardwareProperties?.reality == "physical",
              let udid = selected.hardwareProperties?.udid,
              !udid.isEmpty, udid.utf8.count <= 64,
              udid.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0 == 45 }),
              response.result.devices.filter({ $0.hardwareProperties?.udid?.caseInsensitiveCompare(udid) == .orderedSame }).count == 1 else {
            throw EngineError(.connect, .profile, "The selected physical device could not be matched uniquely to the reviewed provisioning profile.")
        }
        let entries = profileDevices.filter { $0.caseInsensitiveCompare(udid) == .orderedSame }
        guard entries.count == 1, let profileEntry = entries.first else {
            throw EngineError(.connect, .profile, "The selected physical device is not uniquely listed in the reviewed profile.")
        }
        return (record, profileEntry)
    }
}

#if os(macOS)
/// Xcode-backed read-only adapter for the Mac host. Call only for an explicitly
/// requested, authorized discovery operation. No pairing, install or refresh commands.
public struct MacCoreDeviceInventory: DeviceInventory {
    public init() {}

    public func devices() async throws -> [DeviceRecord] {
        try await Task.detached(priority: .utility) {
            try CoreDeviceInventoryReport.parse(Self.readReport(arguments: ["list", "devices"]))
        }.value
    }

    /// Explicit read-only qualification for a disposable fixture; no device changes.
    public func matchProfileTarget(device: DeviceRecord.ID, transport: DeviceRecord.Transport,
                                   profileDevices: [String]) async throws -> DeviceRecord {
        try await Task.detached(priority: .utility) {
            if transport == .network { try WirelessTrialGate.requireCableFree() }
            return try CoreDeviceInventoryReport.matchProfileTarget(
                Self.readReport(arguments: ["list", "devices"]), device: device,
                transport: transport, profileDevices: profileDevices)
        }.value
    }

    /// Explicit local signing target lookup. Returns only a value already present in
    /// the selected provisioning profile, and it must stay inside the signing adapter.
    public func signingProfileDevice(device: DeviceRecord.ID, transport: DeviceRecord.Transport,
                                     profileDevices: [String]) throws -> String {
        if transport == .network { try WirelessTrialGate.requireCableFree() }
        return try CoreDeviceInventoryReport.signingProfileEntry(Self.readReport(arguments: ["list", "devices"]),
                                                                 device: device, transport: transport, profileDevices: profileDevices)
    }

    // Shared bounded JSON runner for the fixed read-only query callers within ConnectEngine.
    static func readReport(arguments: [String]) throws -> Data {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("report.json")
        let result = BoundedProcess(executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
                                    arguments: ["devicectl"] + arguments + ["--timeout", "10", "--json-output", output.path],
                                    timeout: 20, limit: 64 << 10).run()
        guard case .exited(let status, _, _, let truncated) = result, status == 0, !truncated else {
            throw EngineError(.connect, .transport, "The Xcode device query did not complete successfully.")
        }
        let handle = try FileHandle(forReadingFrom: output)
        defer { try? handle.close() }
        var bytes = Data()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            guard chunk.count <= CoreDeviceInventoryReport.maximumBytes - bytes.count else {
                throw EngineError(.connect, .transport, "Device report exceeds the size limit.")
            }
            bytes.append(chunk)
        }
        return bytes
    }
}
#endif
