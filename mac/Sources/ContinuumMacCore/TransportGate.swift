import Foundation

public enum DeviceTransport: String, Codable, Equatable, Sendable { case usb, wireless }

// Explicit route choice is part of the reviewed install-plan digest. It is not
// an address, pairing secret or identifier exposed in logs. No automatic
// substitution of USB for wireless, a different adapter, or another device.
public struct TransportBinding: Codable, Equatable, Sendable {
    public let deviceReference: String
    public let transport: DeviceTransport
    public let adapter: String
    public let routeSession: String

    public init(deviceReference: String, transport: DeviceTransport, adapter: String, routeSession: String) {
        self.deviceReference = deviceReference
        self.transport = transport
        self.adapter = adapter
        self.routeSession = routeSession
    }
}

public enum RouteReachability: String, Equatable, Sendable { case unknown, offline, locked, untrusted, available }

// These are an adapter's observed capabilities, not promises inferred from
// a Bonjour advertisement, pairing file, or the device's display name.
public struct RouteObservation: Equatable, Sendable {
    public let binding: TransportBinding
    public let observedAt: Date
    public let reachability: RouteReachability
    public let hardwareIdentityVerified: Bool
    public let uniqueMatch: Bool
    public let privateAuthenticatedChannel: Bool
    public let stageReadbackQualified: Bool
    public let independentInventoryQualified: Bool
    public let simulated: Bool

    public init(binding: TransportBinding, observedAt: Date, reachability: RouteReachability,
                hardwareIdentityVerified: Bool, uniqueMatch: Bool, privateAuthenticatedChannel: Bool,
                stageReadbackQualified: Bool, independentInventoryQualified: Bool, simulated: Bool) {
        self.binding = binding
        self.observedAt = observedAt
        self.reachability = reachability
        self.hardwareIdentityVerified = hardwareIdentityVerified
        self.uniqueMatch = uniqueMatch
        self.privateAuthenticatedChannel = privateAuthenticatedChannel
        self.stageReadbackQualified = stageReadbackQualified
        self.independentInventoryQualified = independentInventoryQualified
        self.simulated = simulated
    }
}

// Conforming adapters provide a fresh read-only observation and enforce the
// same selected session inside their stage/submit operations. No conforming
// production backend exists yet.
public protocol RouteObservationProviding: Sendable {
    func observeRoute(for plan: InstallPlan) -> RouteObservation?
}

public enum TransportBlocker: String, Equatable, Sendable {
    case missingChoice, missingObservation, wrongDeviceOrRoute, staleObservation, unavailable, identityUncertain,
         unauthenticatedChannel, uploadReadbackUnqualified, independentInventoryUnqualified, simulatedOnly
}

public enum TransportReadiness: Equatable, Sendable {
    case readyForReview
    case blocked(TransportBlocker)
}

// No adapter is connected here. A ready observation is only an input to owner
// review, never permission to send. A real adapter must independently produce
// fresh evidence, stage/read back exact bytes and reconcile under the journal.
public enum TransportGate {
    public static let observationLifetime: TimeInterval = 60

    public static func evaluate(plan: InstallPlan, observation: RouteObservation, now: Date) -> TransportReadiness {
        guard let choice = plan.transportBinding else { return .blocked(.missingChoice) }
        return evaluate(device: plan.device, choice: choice, observation: observation, now: now)
    }

    public static func evaluate(device: String, choice: TransportBinding, observation: RouteObservation, now: Date) -> TransportReadiness {
        guard !device.isEmpty, choice.deviceReference == device, !choice.adapter.isEmpty, !choice.routeSession.isEmpty,
              choice == observation.binding else { return .blocked(.wrongDeviceOrRoute) }
        let age = now.timeIntervalSince(observation.observedAt)
        guard age.isFinite, age >= 0, age <= observationLifetime else { return .blocked(.staleObservation) }
        guard observation.reachability == .available else { return .blocked(.unavailable) }
        guard observation.hardwareIdentityVerified, observation.uniqueMatch else { return .blocked(.identityUncertain) }
        guard observation.privateAuthenticatedChannel else { return .blocked(.unauthenticatedChannel) }
        guard observation.stageReadbackQualified else { return .blocked(.uploadReadbackUnqualified) }
        guard observation.independentInventoryQualified else { return .blocked(.independentInventoryUnqualified) }
        guard !observation.simulated else { return .blocked(.simulatedOnly) }
        return .readyForReview
    }
}
