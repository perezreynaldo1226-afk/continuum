import AccountEngine
import ContinuumCore
import Foundation
import XCTest
@testable import AccountUI

@MainActor
final class AccountUITests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("continuum-accountui-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testViewModelConsentGateTwoFactorAndCertificateLifecycle() async throws {
        let dir = try makeTempDir()
        let ledger = AccountLedgerStore(fileURL: dir.appendingPathComponent("account.json"))
        let client = MockAccountPortalClient()
        await client.setRequiresTwoFactor(true, code: "246810")
        let engine = AccountEngine(portalClient: client, ledger: ledger)
        let vm = AccountViewModel(engine: engine)
        let account = AccountRef(id: "fixture@example.com", displayLabel: "fixture@example.com")

        // Unconfirmed sign-in sets notice and leaves session nil.
        await vm.signIn(
            account: account,
            consent: AccountMutationConsent(action: .signIn, summary: "Sign in", ownerConfirmed: false, confirmedAt: Self.now)
        )
        XCTAssertNil(vm.session)
        XCTAssertNotNil(vm.noticeMessage)

        // Confirmed sign-in triggers 2FA challenge, then completes.
        await vm.signIn(
            account: account,
            consent: AccountMutationConsent(action: .signIn, summary: "Sign in", ownerConfirmed: true, confirmedAt: Self.now)
        )
        XCTAssertNotNil(vm.pendingTwoFactorChallengeID)
        await vm.submitTwoFactor(code: "246810")
        XCTAssertNotNil(vm.session)
        XCTAssertNil(vm.pendingTwoFactorChallengeID)
        XCTAssertEqual(vm.selectedTeam?.id, "MOCKTEAM01")

        // Create and revoke certificate via view-model.
        await vm.createCertificate(
            keyReference: "keychain:mock-1",
            consent: AccountMutationConsent(action: .createCertificate, summary: "Create cert", ownerConfirmed: true, confirmedAt: Self.now)
        )
        XCTAssertEqual(vm.certificates.count, 1)
        let serial = vm.certificates[0].certificateSerial

        await vm.revokeCertificate(
            serial: serial,
            consent: AccountMutationConsent(action: .revokeCertificate, summary: "Revoke cert", ownerConfirmed: true, confirmedAt: Self.now)
        )
        XCTAssertTrue(vm.certificates.isEmpty)

        vm.signOut()
        XCTAssertNil(vm.session)
        XCTAssertTrue(vm.teams.isEmpty)
    }
}
