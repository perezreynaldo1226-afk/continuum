#if os(macOS)
import Combine
import ConnectEngine
import ContinuumCore
import Foundation

/// Immutable selection; changing package, identity, profile or device cannot
/// redirect a reviewed transfer. No private key, password or phone ID is logged.
public struct MacHandoffSelection: Equatable, Sendable {
    public let device: DeviceRecord.ID
    public let source: PackageDigest
    public let profile: PackageDigest
    public let certificate: String
    public let identifier: String

    public init(review: MacSigningReview, device: DeviceRecord.ID) {
        self.device = device
        source = review.source
        profile = review.profileDigest
        certificate = review.identity.id
        identifier = review.part.installedIdentifier
    }

    init(device: DeviceRecord.ID, source: PackageDigest, profile: PackageDigest, certificate: String, identifier: String) {
        self.device = device
        self.source = source
        self.profile = profile
        self.certificate = certificate
        self.identifier = identifier
    }
}

protocol MacHandoffSession: Sendable {
    func review() async throws -> MacHandoffReview
    func confirm(_ review: MacHandoffReview, typedConfirmation: String) async throws -> MacHandoffDelivery
    func verifyReceipt() async throws -> IdentityHandoffReceipt
}

extension MacCertificateHandoff: MacHandoffSession {}

/// Single session owned by the Mac workspace, not the transient tab view.
/// A transfer attempt (including an uncertain error) is terminal for sending.
/// Only receipt readback can be repeated. Never persist/display raw errors.
@MainActor
public final class MacHandoffController: ObservableObject {
    public enum Phase: Equatable {
        case idle, reviewing, ready, transferring, awaitingReceipt, checkingReceipt, verified, stopped
    }

    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var selection: MacHandoffSelection?
    @Published public private(set) var request: MacHandoffReview?
    @Published public private(set) var copyReportedSuccess: Bool?
    @Published public private(set) var localStagingRemoved: Bool?
    @Published public private(set) var message: String?
    @Published public private(set) var codeRevealed = false
    private var code: String?
    private var session: (any MacHandoffSession)?

    public init() {}

    public var busy: Bool {
        phase == .reviewing || phase == .transferring || phase == .checkingReceipt
    }

    public func canConfirm(_ typed: String, current: MacHandoffSelection?, now: Date = Date()) -> Bool {
        guard phase == .ready, let selection, selection == current,
              let request, typed == "TRANSFER" else { return false }
        return request.request.valid(at: now) && now.timeIntervalSince(request.reviewedAt) <= 120 &&
            now >= request.reviewedAt
    }

    public func begin(review: MacSigningReview, device: DeviceRecord.ID) async {
        guard phase == .idle else { return }
        do {
            let session = try MacCertificateHandoff(review: review, device: device)
            await begin(session: session, selection: MacHandoffSelection(review: review, device: device))
        } catch {
            message = "The selected signing inputs cannot be used for this transfer."
        }
    }

    func begin(session: any MacHandoffSession, selection: MacHandoffSelection) async {
        guard phase == .idle else { return }
        phase = .reviewing
        message = nil
        self.selection = selection
        self.session = session
        do {
            let reviewed = try await session.review()
            guard reviewed.device == selection.device,
                  reviewed.request.identifier == selection.identifier,
                  reviewed.request.certificateSHA1 == selection.certificate,
                  reviewed.request.profileSHA256 == selection.profile.sha256,
                  reviewed.request.valid(at: Date()) else {
                throw MacCertificateHandoff.refusal()
            }
            request = reviewed
            phase = .ready
        } catch {
            phase = .idle
            discardReview()
            message = "No matching fresh request. Open the importer-capable Sentinel and verify the selected USB device and signing inputs."
        }
    }

    public func discardReview() {
        guard phase == .idle || phase == .ready else { return }
        // An in-flight read-only review cannot be cancelled by UI while awaiting.
        request = nil
        selection = nil
        session = nil
        message = nil
        phase = .idle
    }

    public func confirm(_ typed: String, current: MacHandoffSelection?) async {
        guard canConfirm(typed, current: current), let session, let request else { return }
        phase = .transferring
        message = nil
        do {
            let result = try await session.confirm(request, typedConfirmation: typed)
            guard result.requestID == request.request.requestID,
                  IdentityHandoffRequest.isHex(result.oneTimeCode, length: 32) else {
                throw MacCertificateHandoff.refusal()
            }
            copyReportedSuccess = result.toolReportedCopy
            localStagingRemoved = result.localStagingRemoved
            if request.request.expiresAt > Date() { code = result.oneTimeCode }
            codeRevealed = false
            phase = .awaitingReceipt
        } catch {
            code = nil
            codeRevealed = false
            message = "Transfer stopped or uncertain. Inspect Sentinel and reconcile before any new attempt. Do not retry."
            phase = .stopped
        }
    }

    public func revealCode(current: MacHandoffSelection?, now: Date = Date()) {
        guard phase == .awaitingReceipt, current == selection, localStagingRemoved == true,
              let request, request.request.expiresAt > now, code != nil else { return }
        codeRevealed = true
    }

    public func displayedCode(current: MacHandoffSelection?, now: Date = Date()) -> String? {
        guard codeRevealed, phase == .awaitingReceipt, current == selection, localStagingRemoved == true,
              let request, request.request.expiresAt > now else { return nil }
        return code
    }

    public func hideCode() { codeRevealed = false }

    public func forgetExpiredCode(now: Date = Date()) {
        if let request, request.request.expiresAt <= now {
            code = nil
            hideCode()
        }
    }

    public func verify(current: MacHandoffSelection?) async {
        guard phase == .awaitingReceipt, current == selection, let session else { return }
        hideCode()
        phase = .checkingReceipt
        message = nil
        do {
            _ = try await session.verifyReceipt()
            code = nil
            phase = .verified
        } catch {
            message = "No verified possession receipt yet. Readback can be checked again; do not resend the identity."
            phase = .awaitingReceipt
        }
    }
}
#endif
