#if os(macOS)
import AccountEngine
import AppleSignIn
import ConnectEngine
import ContinuumCore
import Foundation
import SigningEngine

/// A request is bound to the exact already-reviewed fixture, identity and device.
/// No registration, certificate creation/revocation or signing is performed here.
public struct MacAccountRenewalRequest: Sendable {
    public let review: MacSigningReview
    public let device: DeviceRecord.ID
    public let transport: DeviceRecord.Transport

    public init(review: MacSigningReview, device: DeviceRecord.ID, transport: DeviceRecord.Transport) {
        self.review = review
        self.device = device
        self.transport = transport
    }
}

public enum MacAccountRenewal {
    public static func validateScope(_ request: MacAccountRenewalRequest, team: String) throws {
        guard request.transport == .usb || request.transport == .network,
              request.review.profile.metadata.team == team,
              request.review.part.installedIdentifier == "org.continuum.next.sentinel." + team else {
            throw EngineError(.signing, .profile, "The reviewed Sentinel and selected account team do not match.")
        }
    }

    public static func reserve(oldProfile: PackageDigest, directory: URL) throws {
        let hash = oldProfile.sha256
        guard hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw AccountError.wrongStep
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let marker = directory.appendingPathComponent(hash + ".attempt")
        try Data("profile request reserved\n".utf8).write(to: marker, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: marker)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    /// Fetch only an existing App ID's profile, using the hardware UDID resolved locally
    /// from the old profile and fresh device report. Do not persist, display or log the UDID.
    public static func fetch(request: MacAccountRenewalRequest, session: AccountSessionRef,
                             team: String, engine: AccountEngine, portal: AppleAccountPortal,
                             consent: AccountMutationConsent, attemptDirectory: URL) async throws -> Profile {
        try validateScope(request, team: team)
        guard consent.ownerConfirmed, consent.action == .provisionProfile else {
            throw AccountError.consentRequired(.provisionProfile)
        }
        let udid = try await Task.detached(priority: .utility) {
            try MacCoreDeviceInventory().signingProfileDevice(device: request.device, transport: request.transport,
                                                               profileDevices: request.review.profile.devices)
        }.value
        let snapshot = try await engine.portalSnapshot(session: session, team: team, at: Date())
        guard snapshot.isCurrent(team, at: Date()), snapshot.contains(request.review.part.installedIdentifier) else {
            throw EngineError(.signing, .profile, "The existing App ID could not be confirmed. No registration was attempted.")
        }
        // One attempt per old profile digest, persisted before requesting a new
        // profile. Even uncertain results leave this marker for manual review.
        try reserve(oldProfile: request.review.profileDigest, directory: attemptDirectory)
        let meta = try await engine.profile(session: session, team: team,
            installedIdentifier: request.review.part.installedIdentifier, devices: [DeviceRecord.ID(udid)], consent: consent)
        guard let bytes = await portal.profileFile(uuid: meta.uuid), !bytes.isEmpty, bytes.count <= 4 * 1024 * 1024 else {
            throw EngineError(.signing, .profile, "No bounded profile bytes were returned.")
        }
        let profile = try Profile(plist: Profile.decode(bytes), file: bytes)
        guard profile.metadata.uuid == meta.uuid, profile.metadata.team == team,
              profile.metadata.applicationIdentifier == request.review.profile.metadata.applicationIdentifier,
              profile.metadata.expiresAt > request.review.profile.metadata.expiresAt,
              profile.data != request.review.profile.data,
              profile.devices.filter({ $0.caseInsensitiveCompare(udid) == .orderedSame }).count == 1 else {
            throw EngineError(.signing, .profile, "The returned profile is not a later matching profile for this device.")
        }
        // The normal Signing review checks exact certificate membership; dispatch still
        // requires the original qualified review and the existing renewal policy.
        return profile
    }
}
#endif
