import ContinuumCore
import Foundation

/// Read-only inventory. Discovery is not an authenticated installation session.
public protocol DeviceInventory: Sendable {
    func devices() async throws -> [DeviceRecord]
}

public struct ConnectEngine: ConnectEngineAPI {
    public static let capabilities: [EngineCapability] = [
        EngineCapability(.connect, "device inventory & route", .macOnly, "Reads CoreDevice/USBMux inventory and validates explicit transport routes."),
        EngineCapability(.connect, "physical install", .unavailable, "Requires qualified LocalDevVPN/lockdown transport and SigningEngine adapter."),
    ]

    private let inventory: any DeviceInventory

    public init(inventory: any DeviceInventory) {
        self.inventory = inventory
    }

    public func devices() async throws -> [DeviceRecord] {
        let records = try await inventory.devices()
        guard records.allSatisfy({ $0.schema == ContractVersion.current && !$0.id.value.isEmpty }),
              Set(records.map(\.id)).count == records.count else {
            throw EngineError(.connect, .device, "Device inventory is invalid or ambiguous.")
        }
        return records.sorted { $0.id.value < $1.id.value }
    }

    /// An explicitly selected route must be present; never silently substitute USB for wireless.
    /// This is an inventory check, not authentication or proof that a device can receive an install.
    public func selectRoute(device: DeviceRecord.ID, transport: DeviceRecord.Transport) async throws -> DeviceRecord {
        let records = try await devices()
        guard let record = records.first(where: { $0.id == device }),
              record.transports.contains(transport) else {
            throw EngineError(.connect, .transport, "Selected device or transport is unavailable.")
        }
        return record
    }

    /// Not connected to an authenticated physical installation adapter yet.
    public func install(_ plan: InstallPlan, signedPackage: URL) async throws -> InstallReceipt {
        throw EngineError(.connect, .unsupported, "Physical installation is not implemented or qualified.")
    }
}
