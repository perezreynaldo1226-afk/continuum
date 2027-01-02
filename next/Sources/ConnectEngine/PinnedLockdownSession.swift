#if os(iOS) && canImport(ContinuumLocalBridge) && CONTINUUM_ENABLE_LOCAL_BRIDGE_TRIAL
import ContinuumCore
import ContinuumLocalBridge
import Dispatch
import Foundation

/// Experimental factory, linked only in a separately qualified local trial
/// build. The caller provides the existing owner-selected pairing record from
/// an app-private credential store; never a network or shared-file lookup.
public struct PinnedLockdownSessionFactory: LocalPairedSessionFactory {
    private let pairingBytes: @Sendable () async throws -> Data

    public init(pairingBytes: @escaping @Sendable () async throws -> Data) {
        self.pairingBytes = pairingBytes
    }

    public func open(selectedDevice: DeviceRecord.ID) async throws -> any LocalPairedSession {
        let bytes = try await pairingBytes()
        guard !bytes.isEmpty, bytes.count <= 256 * 1024 else { throw BridgeSession.refused() }
        let session = BridgeSession()
        try await session.connect(bytes: bytes, device: selectedDevice)
        return session
    }
}

/// Native handle is owned exclusively by this queue, not the main actor or
/// the cooperative Swift concurrency executor. No raw response/error logging.
private final class BridgeSession: LocalPairedSession, @unchecked Sendable {
    private let queue = DispatchQueue(label: "Continuum.LocalBridge.Session")
    private var handle: OpaquePointer?

    deinit {
        // No queued operation can outlive its strong reference to self.
        if let handle { clb_close(handle) }
    }

    func connect(bytes: Data, device: DeviceRecord.ID) async throws {
        try await onQueue {
            guard self.handle == nil else { throw Self.refused() }
            var native: OpaquePointer?
            let status = bytes.withUnsafeBytes { raw in
                device.value.withCString { expected in
                    clb_open(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, expected, &native)
                }
            }
            guard status == 0, let native else { throw Self.refused() }
            self.handle = native
        }
    }

    func authenticatedDevice() async throws -> DeviceRecord.ID {
        try await onQueue { try self.peer() }
    }

    func lookupFixture(identifier: String) async throws -> LocalFixtureTarget {
        try await onQueue {
            guard let handle = self.handle else { throw Self.refused() }
            let device = try self.peer()
            var version = [CChar](repeating: 0, count: 16)
            var build = [CChar](repeating: 0, count: 16)
            let status = identifier.withCString { id in
                version.withUnsafeMutableBufferPointer { v in
                    build.withUnsafeMutableBufferPointer { b in
                        clb_lookup(handle, id, v.baseAddress, v.count, b.baseAddress, b.count)
                    }
                }
            }
            guard status == 0, let v = Self.string(version), let b = Self.string(build) else { throw Self.refused() }
            return LocalFixtureTarget(device: device, identifier: identifier, version: v, build: b)
        }
    }

    func replaceFixture(app: URL, identifier: String) async throws {
        guard app.isFileURL else { throw Self.refused() }
        try await onQueue {
            guard let handle = self.handle else { throw Self.refused() }
            let nonce = UUID().uuidString.lowercased()
            let status = app.path.withCString { p in
                identifier.withCString { id in
                    nonce.withCString { token in clb_upgrade(handle, p, id, token) }
                }
            }
            // A returned command result never means installation verified.
            guard status == 0 else { throw Self.refused() }
        }
    }

    func close() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                if let handle = self.handle { clb_close(handle); self.handle = nil }
                continuation.resume()
            }
        }
    }

    private func peer() throws -> DeviceRecord.ID {
        guard let handle else { throw Self.refused() }
        var result = [CChar](repeating: 0, count: 64)
        let status = result.withUnsafeMutableBufferPointer { clb_peer(handle, $0.baseAddress, $0.count) }
        guard status == 0, let actual = Self.string(result) else { throw Self.refused() }
        return .init(actual)
    }

    private static func string(_ bytes: [CChar]) -> String? {
        guard let end = bytes.firstIndex(of: 0), end > 0 else { return nil }
        return String(bytes: bytes[..<end].map { UInt8(bitPattern: $0) }, encoding: .utf8)
    }

    private func onQueue<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try operation()) }
                catch { continuation.resume(throwing: Self.refused()) }
            }
        }
    }

    static func refused() -> EngineError {
        EngineError(.connect, .transport, "The pinned local connection or command was refused or uncertain. Do not retry an upgrade.")
    }
}
#endif
