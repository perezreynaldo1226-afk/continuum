#if os(macOS)
import ConnectEngine
import ContinuumCore
import Foundation
@testable import MacSigningAdapter
import XCTest

private actor MockHandoffSession: MacHandoffSession {
    let reviewed: MacHandoffReview
    let failSend: Bool
    let failReceipt: Bool
    let cleanup: Bool
    private(set) var confirmations = 0
    private(set) var readbacks = 0

    init(reviewed: MacHandoffReview, failSend: Bool = false, failReceipt: Bool = false, cleanup: Bool = true) {
        self.reviewed = reviewed
        self.failSend = failSend
        self.failReceipt = failReceipt
        self.cleanup = cleanup
    }

    func review() async throws -> MacHandoffReview { reviewed }
    func confirm(_ review: MacHandoffReview, typedConfirmation: String) async throws -> MacHandoffDelivery {
        confirmations += 1
        if failSend { throw MacCertificateHandoff.refusal() }
        return MacHandoffDelivery(requestID: review.request.requestID,
            oneTimeCode: String(repeating: "a", count: 32), toolReportedCopy: false,
            localStagingRemoved: cleanup)
    }
    func verifyReceipt() async throws -> IdentityHandoffReceipt {
        readbacks += 1
        if failReceipt { throw MacCertificateHandoff.refusal() }
        return IdentityHandoffReceipt(requestID: reviewed.request.requestID,
            pkcs12SHA256: String(repeating: "b", count: 64), deviceOnlyStorage: true,
            stagingRemoved: true, signature: Data([1]))
    }
}

final class MacHandoffControllerTests: XCTestCase {
    private func fixture() -> (MacHandoffSelection, MacHandoffReview) {
        let now = Date()
        let device = DeviceRecord.ID("fixture")
        let selection = MacHandoffSelection(device: device,
            source: .init(size: 1, sha256: String(repeating: "1", count: 64)),
            profile: .init(size: 2, sha256: String(repeating: "2", count: 64)),
            certificate: String(repeating: "3", count: 40),
            identifier: "org.continuum.next.sentinel.ABCDE12345")
        let request = IdentityHandoffRequest(requestID: UUID(), identifier: selection.identifier,
            certificateSHA1: selection.certificate, profileSHA256: selection.profile.sha256,
            challenge: Data(repeating: 4, count: 32), createdAt: now,
            expiresAt: now.addingTimeInterval(240))
        return (selection, MacHandoffReview(request: request, device: device, nonce: UUID(), reviewedAt: now))
    }

    @MainActor
    func testSelectionAndTypedApprovalGateThenReadback() async {
        let (selection, reviewed) = fixture()
        let session = MockHandoffSession(reviewed: reviewed)
        let controller = MacHandoffController()
        await controller.begin(session: session, selection: selection)
        XCTAssertEqual(controller.phase, .ready)
        await controller.confirm("transfer", current: selection)
        await controller.confirm("TRANSFER", current: nil)
        XCTAssertFalse(controller.canConfirm("TRANSFER", current: selection, now: reviewed.reviewedAt.addingTimeInterval(121)))
        let before = await session.confirmations
        XCTAssertEqual(before, 0)
        await controller.confirm("TRANSFER", current: selection)
        XCTAssertEqual(controller.phase, .awaitingReceipt)
        XCTAssertEqual(controller.copyReportedSuccess, false)
        XCTAssertNil(controller.displayedCode(current: selection))
        controller.revealCode(current: selection)
        XCTAssertNotNil(controller.displayedCode(current: selection))
        XCTAssertNil(controller.displayedCode(current: nil))
        controller.hideCode()
        XCTAssertNil(controller.displayedCode(current: selection))
        controller.revealCode(current: selection)
        XCTAssertNil(controller.displayedCode(current: selection, now: reviewed.request.expiresAt))
        controller.forgetExpiredCode(now: reviewed.request.expiresAt)
        XCTAssertNil(controller.displayedCode(current: selection))
        await controller.confirm("TRANSFER", current: selection)
        let count = await session.confirmations
        XCTAssertEqual(count, 1)
        await controller.verify(current: nil)
        XCTAssertEqual(controller.phase, .awaitingReceipt)
        await controller.verify(current: selection)
        XCTAssertEqual(controller.phase, .verified)
        XCTAssertNil(controller.displayedCode(current: selection))
    }

    @MainActor
    func testUncertainThrowBlocksAnotherSendAndNewSession() async {
        let (selection, reviewed) = fixture()
        let session = MockHandoffSession(reviewed: reviewed, failSend: true)
        let controller = MacHandoffController()
        await controller.begin(session: session, selection: selection)
        await controller.confirm("TRANSFER", current: selection)
        XCTAssertEqual(controller.phase, .stopped)
        controller.discardReview()
        await controller.begin(session: session, selection: selection)
        await controller.confirm("TRANSFER", current: selection)
        XCTAssertEqual(controller.phase, .stopped)
        let count = await session.confirmations
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testReceiptFailureAllowsReadbackOnlyAndCleanupFailureHidesCode() async {
        let (selection, reviewed) = fixture()
        let session = MockHandoffSession(reviewed: reviewed, failReceipt: true, cleanup: false)
        let controller = MacHandoffController()
        await controller.begin(session: session, selection: selection)
        await controller.confirm("TRANSFER", current: selection)
        controller.revealCode(current: selection)
        XCTAssertNil(controller.displayedCode(current: selection))
        await controller.verify(current: selection)
        await controller.verify(current: selection)
        XCTAssertEqual(controller.phase, .awaitingReceipt)
        let readbacks = await session.readbacks
        let confirmations = await session.confirmations
        XCTAssertEqual(readbacks, 2)
        XCTAssertEqual(confirmations, 1)
    }
}
#endif
