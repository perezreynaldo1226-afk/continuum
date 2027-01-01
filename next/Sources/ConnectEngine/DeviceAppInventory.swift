import ContinuumCore
import Foundation

/// A CoreDevice app-inventory observation, not proof of installed signature,
/// profile expiry, executable bytes or app data.
public struct DeviceAppObservation: Equatable, Sendable {
    public let device: DeviceRecord.ID
    public let identifier: String
    public let version: String?
    public let build: String?
    public let builtByDeveloper: Bool?
}

public enum DeviceAppInventoryReport {
    private struct Envelope: Decodable {
        struct Info: Decodable {
            let commandType: String
            let outcome: String
            let jsonVersion: Int?
        }
        struct Result: Decodable {
            struct App: Decodable {
                let bundleIdentifier: String
                let version: String?
                let bundleVersion: String?
                let builtByDeveloper: Bool?
            }
            let deviceIdentifier: String
            let matchingBundleIdentifier: String
            let removableAppsIncluded: Bool
            let apps: [App]
        }
        let info: Info
        let result: Result
    }

    /// An absent matching app is distinct from an unreadable or mismatched report.
    public static func parse(_ bytes: Data, device: DeviceRecord.ID, identifier: String) throws -> DeviceAppObservation? {
        func refuse() -> EngineError {
            EngineError(.connect, .device, "The installed-app inventory did not match the requested device and app.")
        }
        guard bytes.count <= CoreDeviceInventoryReport.maximumBytes, !identifier.isEmpty,
              let expectedDevice = UUID(uuidString: device.value),
              let report = try? JSONDecoder().decode(Envelope.self, from: bytes),
              report.info.commandType == "devicectl.device.info.apps",
              report.info.outcome == "success",
              report.info.jsonVersion.map({ (2...6).contains($0) }) ?? true,
              UUID(uuidString: report.result.deviceIdentifier) == expectedDevice,
              report.result.matchingBundleIdentifier == identifier,
              report.result.removableAppsIncluded,
              report.result.apps.allSatisfy({ $0.bundleIdentifier == identifier }),
              report.result.apps.count <= 1 else { throw refuse() }
        guard let app = report.result.apps.first else { return nil }
        return DeviceAppObservation(device: device, identifier: app.bundleIdentifier, version: app.version,
                                    build: app.bundleVersion, builtByDeveloper: app.builtByDeveloper)
    }
}

#if os(macOS)
extension MacCoreDeviceInventory {
    /// Final synchronous read-only check from the trial's background worker.
    /// Apple does not provide an atomic no-replacement or transport-lock primitive here.
    public func requireFreshTrialTarget(device: DeviceRecord.ID, transport: DeviceRecord.Transport,
                                        profileDevices: [String], identifier: String) throws {
        if transport == .network { try WirelessTrialGate.requireCableFree() }
        _ = try CoreDeviceInventoryReport.matchProfileTarget(Self.readReport(arguments: ["list", "devices"]),
                                                             device: device, transport: transport, profileDevices: profileDevices)
        guard try Self.readApp(device: device, identifier: identifier) == nil else {
            throw EngineError(.connect, .device, "The selected app is already listed on this device; no trial was dispatched.")
        }
    }

    /// Synchronous final read-only observation for a renewal worker.
    public func requireRenewalTarget(device: DeviceRecord.ID, profileDevices: [String],
                                     identifier: String) throws -> DeviceAppObservation {
        try requireReplacementTarget(device: device, transport: .network, profileDevices: profileDevices, identifier: identifier)
    }

    /// Exact selected development app and profile member; wireless only while cable-free.
    public func requireReplacementTarget(device: DeviceRecord.ID, transport: DeviceRecord.Transport,
                                         profileDevices: [String], identifier: String) throws -> DeviceAppObservation {
        if transport == .network { try WirelessTrialGate.requireCableFree() }
        _ = try CoreDeviceInventoryReport.matchProfileTarget(Self.readReport(arguments: ["list", "devices"]),
                                                             device: device, transport: transport, profileDevices: profileDevices)
        guard let app = try Self.readApp(device: device, identifier: identifier) else {
            throw EngineError(.connect, .device, "The existing Sentinel installation is not listed.")
        }
        guard app.builtByDeveloper == true else {
            throw EngineError(.connect, .identity, "The installed Sentinel is not reported as a development app.")
        }
        if transport == .network { try WirelessTrialGate.requireCableFree() }
        return app
    }

    /// Query only the explicitly selected app on the explicitly selected device.
    public func inspectApp(device: DeviceRecord.ID, identifier: String) async throws -> DeviceAppObservation? {
        try await Task.detached(priority: .utility) { try Self.readApp(device: device, identifier: identifier) }.value
    }

    private static func readApp(device: DeviceRecord.ID, identifier: String) throws -> DeviceAppObservation? {
        guard let uuid = UUID(uuidString: device.value), !identifier.isEmpty, identifier.utf8.count <= 255,
              identifier.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 }) else {
            throw EngineError(.connect, .device, "The requested device or app identifier is invalid.")
        }
        let bytes = try Self.readReport(arguments: ["device", "info", "apps", "--device", uuid.uuidString,
                                                    "--bundle-id", identifier])
        return try DeviceAppInventoryReport.parse(bytes, device: device, identifier: identifier)
    }
}
#endif
