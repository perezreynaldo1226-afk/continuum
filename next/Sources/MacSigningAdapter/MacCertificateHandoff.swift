#if os(macOS)
import ConnectEngine
import ContinuumCore
import Darwin
import Foundation
import Security
import SigningEngine

struct HandoffBinding: Sendable {
    let device: DeviceRecord.ID
    let identifier: String
    let certificate: Data
    let fingerprint: String
    let profile: String
    let expiry: Date

    func matches(_ request: IdentityHandoffRequest, now: Date) -> Bool {
        expiry > now && request.valid(at: now) && request.identifier == identifier &&
        request.certificateSHA1 == fingerprint && request.profileSHA256 == profile
    }
}

struct HandoffCopyResult: Sendable {
    let reportedSuccess: Bool
    let cleanupConfirmed: Bool
}

protocol MacHandoffChannel: Sendable {
    func request(_ binding: HandoffBinding) throws -> IdentityHandoffRequest
    func deliver(_ payload: Data, request: IdentityHandoffRequest, binding: HandoffBinding) -> HandoffCopyResult
    func receipt(_ request: IdentityHandoffRequest, binding: HandoffBinding) throws -> IdentityHandoffReceipt
}

public struct MacHandoffReview: Equatable, Sendable {
    public let request: IdentityHandoffRequest
    public let device: DeviceRecord.ID
    let nonce: UUID
    let reviewedAt: Date
}

/// Secret is intentionally not Codable or included in textual descriptions.
/// Show only in the foreground to the owner; never log or persist it.
public struct MacHandoffDelivery: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let requestID: UUID
    public let oneTimeCode: String
    public let toolReportedCopy: Bool
    public let localStagingRemoved: Bool
    public var description: String { "MacHandoffDelivery(redacted)" }
    public var debugDescription: String { description }
}

/// Sentinel-only development flow. Does not create, revoke or renew certificates.
/// The production initializer binds to a previously verified fixture installation.
public actor MacCertificateHandoff {
    private let binding: HandoffBinding
    private let exporter: any MacPKCS12Exporting
    private let channel: any MacHandoffChannel
    private let validateTarget: @Sendable () async throws -> Void
    private let reserve: @Sendable (UUID) throws -> Void
    private let verifyProof: @Sendable (Data, Data, Data) -> Bool
    private var pending: MacHandoffReview?
    private var delivered: (request: IdentityHandoffRequest, digest: String)?
    private var busy = false
    private var consumed = false

    public init(review: MacSigningReview, device: DeviceRecord.ID) throws {
        let certs = review.profile.certificates.filter { SystemMacPKCS12Exporter.sha1($0) == review.identity.id }
        guard review.part.originalIdentifier == "org.continuum.next.sentinel",
              review.part.installedIdentifier == "org.continuum.next.sentinel." + review.profile.metadata.team,
              review.profile.covers(review.part.installedIdentifier),
              review.profile.metadata.expiresAt > Date(),
              review.profileDigest.sha256 == SystemMacPKCS12Exporter.sha256(review.profile.data),
              certs.count == 1, let cert = certs.first,
              UUID(uuidString: device.value) != nil else { throw Self.refusal() }
        let identity = try Profile.identity(certificate: cert, team: review.profile.metadata.team, keyReference: review.identity.id)
        let target = HandoffBinding(device: device, identifier: review.part.installedIdentifier,
            certificate: cert, fingerprint: review.identity.id, profile: review.profileDigest.sha256,
            expiry: min(review.profile.metadata.expiresAt, identity.expiresAt))
        self.binding = target
        self.exporter = SystemMacPKCS12Exporter()
        self.channel = CoreDeviceHandoffChannel()
        self.validateTarget = {
            let verified = try await MacSigningWorkflow.verifyFixtureInstallation(review: review, device: device, transport: .usb)
            guard verified.source == review.source,
                  verified.installation.device == device,
                  verified.installation.installedIdentifier == target.identifier else { throw Self.refusal() }
        }
        self.reserve = { id in try Self.reserveAttempt(target, id: id) }
        self.verifyProof = { cert, message, signature in
            guard let certificate = SecCertificateCreateWithData(nil, cert as CFData),
                  let key = SecCertificateCopyKey(certificate) else { return false }
            return SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                         message as CFData, signature as CFData, nil)
        }
    }

    init(binding: HandoffBinding, exporter: any MacPKCS12Exporting, channel: any MacHandoffChannel,
         validateTarget: @escaping @Sendable () async throws -> Void,
         reserve: @escaping @Sendable (UUID) throws -> Void,
         verifyProof: @escaping @Sendable (Data, Data, Data) -> Bool) {
        self.binding = binding
        self.exporter = exporter
        self.channel = channel
        self.validateTarget = validateTarget
        self.reserve = reserve
        self.verifyProof = verifyProof
    }

    /// Read-only. The recipient must initiate a fresh request in the foreground.
    public func review() async throws -> MacHandoffReview {
        guard !busy, !consumed else { throw Self.refusal() }
        busy = true
        pending = nil
        defer { busy = false }
        try await validateTarget()
        let request = try channel.request(binding)
        let now = Date()
        guard binding.matches(request, now: now) else { throw Self.refusal() }
        let result = MacHandoffReview(request: request, device: binding.device, nonce: UUID(), reviewedAt: now)
        pending = result
        return result
    }

    /// Re-check the exact recipient then reserve the attempt before exporting.
    /// No retry of an uncertain copy, and no success claim without a receipt.
    public func confirm(_ review: MacHandoffReview, typedConfirmation: String) async throws -> MacHandoffDelivery {
        guard !busy, !consumed, pending == review, typedConfirmation == "TRANSFER",
              Date().timeIntervalSince(review.reviewedAt) <= 120 else { throw Self.refusal() }
        busy = true
        pending = nil
        defer { busy = false }
        try await validateTarget()
        guard try channel.request(binding) == review.request,
              binding.matches(review.request, now: Date()) else { throw Self.refusal() }
        try reserve(review.request.requestID)
        consumed = true
        let password = try SystemMacPKCS12Exporter.newCode()
        let payload = try exporter.export(certificate: binding.certificate, fingerprint: binding.fingerprint, password: password)
        guard !payload.isEmpty, payload.count <= 256 * 1024 else { throw Self.refusal() }
        try await validateTarget()
        guard try channel.request(binding) == review.request,
              binding.matches(review.request, now: Date()) else { throw Self.refusal() }
        delivered = (review.request, SystemMacPKCS12Exporter.sha256(payload))
        let result = channel.deliver(payload, request: review.request, binding: binding)
        return MacHandoffDelivery(requestID: review.request.requestID, oneTimeCode: password,
                                  toolReportedCopy: result.reportedSuccess, localStagingRemoved: result.cleanupConfirmed)
    }

    /// Verifies possession of the original RSA private key. Storage/removal
    /// claims are receiver assertions, not independent hardware attestation.
    public func verifyReceipt() async throws -> IdentityHandoffReceipt {
        guard !busy, let delivered else { throw Self.refusal() }
        busy = true
        defer { busy = false }
        try await validateTarget()
        let receipt = try channel.receipt(delivered.request, binding: binding)
        guard receipt.schema == 1, receipt.requestID == delivered.request.requestID,
              receipt.pkcs12SHA256 == delivered.digest, receipt.deviceOnlyStorage, receipt.stagingRemoved,
              !receipt.signature.isEmpty, receipt.signature.count <= 1024,
              verifyProof(binding.certificate, receipt.proofMessage(for: delivered.request), receipt.signature)
        else { throw Self.refusal() }
        return receipt
    }

    // Durable one-shot marker, no password, payload or private key on disk.
    // A crash consumes the attempt; the owner must inspect the phone before a
    // genuinely new request. Receipt verification is deliberately session-only.
    private static func reserveAttempt(_ binding: HandoffBinding, id: UUID) throws {
        let fm = FileManager.default
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let root = support.appendingPathComponent("ContinuumNext-IdentityHandoff", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw refusal() }
        let marker = root.appendingPathComponent(SystemMacPKCS12Exporter.sha256(Data(
            (binding.device.value + ":" + binding.identifier + ":" + id.uuidString).utf8)))
        guard mkdir(marker.path, 0o700) == 0 else { throw refusal() }
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw refusal() }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw refusal() }
    }

    static func refusal() -> EngineError {
        EngineError(.signing, .identity, "The identity handoff is not authorized or could not be verified. Do not automatically retry.")
    }
}
#endif
