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

    func testViewModelRestoreSessionAndSignOutClearsPortalSession() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("account-ui-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let account = AccountRef(id: "owner@example.com", displayLabel: "Owner")
        actor RestorablePortal: AccountPortalClient {
            var storedSession: AccountSessionRef?
            init(account: AccountRef) {
                self.storedSession = AccountSessionRef(
                    account: account,
                    sessionID: "restored-1",
                    issuedAt: Date(),
                    expiresAt: Date().addingTimeInterval(3600)
                )
            }
            func signIn(account: AccountRef, consent: AccountMutationConsent, at now: Date) async throws -> AccountSignInResult {
                .authenticated(storedSession!)
            }
            func submitTwoFactor(challengeID: String, code: String, at now: Date) async throws -> AccountSessionRef { storedSession! }
            func restoreSession(account: AccountRef, at now: Date) async throws -> AccountSessionRef? { storedSession }
            func signOut(_ session: AccountSessionRef) async { storedSession = nil }
            func fetchTeams(session: AccountSessionRef) async throws -> [TeamRecord] {
                [TeamRecord(id: "TEAM1", name: "Owner Team", isFreeAccount: true)]
            }
            func fetchPortalSnapshot(session: AccountSessionRef, team: String, at now: Date) async throws -> PortalSnapshot {
                PortalSnapshot(team: team, takenAt: now, isComplete: true, identifiers: [], remaining: 10)
            }
            func listCertificates(session: AccountSessionRef, team: String) async throws -> [SigningIdentityRef] { [] }
            func requestCertificate(session: AccountSessionRef, team: String, keyReference: String, consent: AccountMutationConsent) async throws -> SigningIdentityRef { throw AccountError.wrongStep }
            func revokeCertificate(session: AccountSessionRef, team: String, serial: String, consent: AccountMutationConsent) async throws {}
            func registerAppID(session: AccountSessionRef, team: String, identifier: String, name: String, consent: AccountMutationConsent) async throws {}
            func fetchProfile(session: AccountSessionRef, team: String, installedIdentifier: String, devices: [DeviceRecord.ID], consent: AccountMutationConsent) async throws -> ProfileMetadata { throw AccountError.wrongStep }
        }

        let portal = RestorablePortal(account: account)
        let ledger = AccountLedgerStore(fileURL: dir.appendingPathComponent("ledger.json"))
        let engine = AccountEngine(portalClient: portal, ledger: ledger)
        let vm = AccountViewModel(engine: engine)

        await vm.restoreSession(account: account)
        XCTAssertEqual(vm.session?.sessionID, "restored-1")
        XCTAssertEqual(vm.teams.map(\.id), ["TEAM1"])

        await vm.signOutAndWait()
        XCTAssertNil(vm.session)
        let remaining = try await portal.restoreSession(account: account, at: Date())
        XCTAssertNil(remaining)
    }
}
