#if os(macOS)
import ConnectEngine
import ContinuumCore
import Foundation
@testable import MacSigningAdapter
import XCTest

private struct InertExporter: MacPKCS12Exporting {
    func export(certificate: Data, fingerprint: String, password: String) throws -> Data {
        guard IdentityHandoffRequest.isHex(password, length: 32) else { throw MacCertificateHandoff.refusal() }
        return Data("inert fixture; not a private key".utf8)
    }
}

private struct InertChannel: MacHandoffChannel {
    let incoming: IdentityHandoffRequest
    let validReceipt: Bool
    func request(_ binding: HandoffBinding) throws -> IdentityHandoffRequest { incoming }
    func deliver(_ payload: Data, request: IdentityHandoffRequest, binding: HandoffBinding) -> HandoffCopyResult {
        // Simulate an uncertain copy, never access a device.
        HandoffCopyResult(reportedSuccess: false, cleanupConfirmed: true)
    }
    func receipt(_ request: IdentityHandoffRequest, binding: HandoffBinding) throws -> IdentityHandoffReceipt {
        IdentityHandoffReceipt(requestID: request.requestID,
            pkcs12SHA256: SystemMacPKCS12Exporter.sha256(Data("inert fixture; not a private key".utf8)),
            deviceOnlyStorage: validReceipt, stagingRemoved: true, signature: Data([42]))
    }
}

final class MacCertificateHandoffTests: XCTestCase {
    private func fixture(wrong: Bool = false, validReceipt: Bool = true,
                         proof: Bool = true) -> MacCertificateHandoff {
        let now = Date()
        let binding = HandoffBinding(device: .init("fixture"), identifier: "org.continuum.next.sentinel.ABCDE12345",
            certificate: Data([1]), fingerprint: String(repeating: "a", count: 40),
            profile: String(repeating: "b", count: 64), expiry: now.addingTimeInterval(600))
        let incoming = IdentityHandoffRequest(requestID: UUID(), identifier: binding.identifier,
            certificateSHA1: wrong ? String(repeating: "f", count: 40) : binding.fingerprint,
            profileSHA256: binding.profile, challenge: Data(repeating: 7, count: 32),
            createdAt: now, expiresAt: now.addingTimeInterval(240))
        return MacCertificateHandoff(binding: binding, exporter: InertExporter(),
            channel: InertChannel(incoming: incoming, validReceipt: validReceipt),
            validateTarget: {}, reserve: { _ in }, verifyProof: { _, _, _ in proof })
    }

    func testWrongCertificateRefusesReview() async throws {
        do {
            _ = try await fixture(wrong: true).review()
            XCTFail("wrong identity accepted")
        } catch let error as EngineError { XCTAssertEqual(error.kind, .identity) }
    }

    func testExplicitConfirmationAndUncertainCopyNeverRetried() async throws {
        let flow = fixture()
        let review = try await flow.review()
        do {
            _ = try await flow.confirm(review, typedConfirmation: "transfer")
            XCTFail("confirmation bypassed")
        } catch let error as EngineError { XCTAssertEqual(error.kind, .identity) }
        let copy = try await flow.confirm(review, typedConfirmation: "TRANSFER")
        XCTAssertFalse(copy.toolReportedCopy)
        XCTAssertTrue(copy.localStagingRemoved)
        XCTAssertTrue(IdentityHandoffRequest.isHex(copy.oneTimeCode, length: 32))
        XCTAssertFalse(copy.description.contains(copy.oneTimeCode))
        do {
            _ = try await flow.confirm(review, typedConfirmation: "TRANSFER")
            XCTFail("request replayed")
        } catch let error as EngineError { XCTAssertEqual(error.kind, .identity) }
        let receipt = try await flow.verifyReceipt()
        XCTAssertEqual(receipt.requestID, copy.requestID)
    }

    func testReceiptRequiresStorageAndProof() async throws {
        for flow in [fixture(validReceipt: false), fixture(proof: false)] {
            let review = try await flow.review()
            _ = try await flow.confirm(review, typedConfirmation: "TRANSFER")
            do {
                _ = try await flow.verifyReceipt()
                XCTFail("invalid receipt accepted")
            } catch let error as EngineError { XCTAssertEqual(error.kind, .identity) }
        }
    }

    func testRequestExpiryAndWireRoundTrip() throws {
        let now = Date()
        let request = IdentityHandoffRequest(requestID: UUID(), identifier: "org.continuum.next.sentinel.ABCDE12345",
            certificateSHA1: String(repeating: "a", count: 40), profileSHA256: String(repeating: "b", count: 64),
            challenge: Data(repeating: 0, count: 32), createdAt: now, expiresAt: now.addingTimeInterval(60))
        let decoded = try JSONDecoder().decode(IdentityHandoffRequest.self, from: JSONEncoder().encode(request))
        XCTAssertEqual(decoded, request)
        XCTAssertTrue(decoded.valid(at: now))
        XCTAssertFalse(decoded.valid(at: now.addingTimeInterval(61)))
        XCTAssertEqual(decoded.stagedFilename, "continuum-handoff-" + request.requestID.uuidString.lowercased() + ".p12")
    }
}
#endif
