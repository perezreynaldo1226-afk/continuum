import ContinuumCore
import Foundation

/// Lower-level bridge to an owner-authorized local paired connection.
/// A production implementation must authenticate the actual service with the
/// paired device credential; a route, stored UDID or VPN status is not proof.
/// Pairing material lives behind this interface, never in a plan or log.
public protocol LocalPairedSessionFactory: Sendable {
    func open(selectedDevice: DeviceRecord.ID) async throws -> any LocalPairedSession
}

/// One authenticated connection context. Identity is read from the actual
/// authenticated peer, not echoed from selectedDevice. The provider owns all
/// sockets and staging handles. No unpair, uninstall, or automatic retry API.
public protocol LocalPairedSession: Sendable {
    func authenticatedDevice() async throws -> DeviceRecord.ID
    func lookupFixture(identifier: String) async throws -> LocalFixtureTarget
    /// Upload the signed developer bundle to a fresh staging name and submit one
    /// in-place upgrade (not uninstall/install). Treat uncertain outcomes as
    /// errors and never retry. Only app-specific staging may be cleaned.
    func replaceFixture(app: URL, identifier: String) async throws
    func close() async
}

/// Concrete coordinator adapter; the protocol-library bridge implementing the
/// factory is separately qualified. No system/network calls in this adapter.
/// Reopens and reauthenticates on every probe and before the one dispatch.
public actor PairedLocalFixtureTransport: LocalFixtureTransport {
    private let factory: any LocalPairedSessionFactory
    private let staging: URL
    private var busy = false
    private var dispatched = false

    public init(factory: any LocalPairedSessionFactory, staging: URL) {
        self.factory = factory
        self.staging = staging
    }

    public func probe(device: DeviceRecord.ID, identifier: String) async throws -> LocalFixtureTarget {
        guard !busy else { throw Self.refusal() }
        try Self.check(device: device, identifier: identifier)
        busy = true
        defer { busy = false }
        try Task.checkCancellation()
        let session = try await open(device)
        do {
            let target = try await Self.readTarget(session, device: device, identifier: identifier)
            try Task.checkCancellation()
            await session.close()
            return target
        } catch {
            await session.close()
            throw Self.refusal()
        }
    }

    public func dispatch(app: URL, target: LocalFixtureTarget, expectedFingerprint: PackageDigest) async throws {
        guard !busy, !dispatched,
              target.version == LocalFixtureTrial.bootstrapVersion,
              target.build == LocalFixtureTrial.bootstrapBuild else { throw Self.refusal() }
        try Self.check(device: target.device, identifier: target.identifier)
        busy = true
        // The outer coordinator reserves durable intent before this method.
        // Even a connection error consumes this transport's dispatch attempt.
        dispatched = true
        defer { busy = false }
        try Task.checkCancellation()
        guard try LocalBundleFingerprint.read(app: app, in: staging) == expectedFingerprint else { throw Self.refusal() }
        let session = try await open(target.device)
        do {
            let observed = try await Self.readTarget(session, device: target.device, identifier: target.identifier)
            guard observed == target,
                  try LocalBundleFingerprint.read(app: app, in: staging) == expectedFingerprint else { throw Self.refusal() }
            try Task.checkCancellation()
            // No await between the last local fingerprint and the single provider call.
            // Provider must keep the same authenticated peer throughout upload/upgrade.
            try await session.replaceFixture(app: app, identifier: target.identifier)
            await session.close()
        } catch {
            await session.close()
            throw Self.refusal()
        }
    }

    private func open(_ device: DeviceRecord.ID) async throws -> any LocalPairedSession {
        do { return try await factory.open(selectedDevice: device) }
        catch { throw Self.refusal() }
    }

    private static func readTarget(_ session: any LocalPairedSession, device: DeviceRecord.ID,
                                   identifier: String) async throws -> LocalFixtureTarget {
        guard try await session.authenticatedDevice() == device else { throw refusal() }
        let observed = try await session.lookupFixture(identifier: identifier)
        guard observed.device == device, observed.identifier == identifier,
              (observed.version == LocalFixtureTrial.bootstrapVersion && observed.build == LocalFixtureTrial.bootstrapBuild) ||
              (observed.version == LocalFixtureTrial.updateVersion && observed.build == LocalFixtureTrial.updateBuild),
              try await session.authenticatedDevice() == device else { throw refusal() }
        return observed
    }

    private static func check(device: DeviceRecord.ID, identifier: String) throws {
        guard !device.value.isEmpty, device.value.utf8.count <= 256,
              identifier.hasPrefix(LocalFixtureTrial.originalIdentifier + "."),
              identifier.utf8.count <= 155,
              identifier.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 45 || $0 == 46 }) else { throw refusal() }
    }

    private static func refusal() -> EngineError {
        EngineError(.connect, .transport, "The authenticated local Sentinel connection or upgrade could not be verified. Do not retry a dispatch.")
    }
}
