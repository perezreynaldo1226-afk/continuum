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
}

#if os(macOS)
/// Xcode-backed read-only adapter for the Mac host. Call only for an explicitly
/// requested, authorized discovery operation. No pairing, install or refresh commands.
public struct MacCoreDeviceInventory: DeviceInventory {
    public init() {}

    public func devices() async throws -> [DeviceRecord] {
        try await Task.detached(priority: .utility) {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let output = directory.appendingPathComponent("devices.json")
            // Reuse the original Mac host's bounded runner; never print its output.
            let result = BoundedProcess(executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
                                        arguments: ["devicectl", "list", "devices", "--timeout", "10", "--json-output", output.path],
                                        timeout: 20, limit: 64 << 10).run()
            switch result {
            case .exited(let status, _, _, _) where status == 0: break
            case .timedOut:
                throw EngineError(.connect, .transport, "Xcode device discovery timed out.")
            case .couldNotStart:
                throw EngineError(.connect, .transport, "Xcode device discovery could not start.")
            default:
                throw EngineError(.connect, .transport, "Xcode device discovery did not complete successfully.")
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
            return try CoreDeviceInventoryReport.parse(bytes)
        }.value
    }
}
#endif
