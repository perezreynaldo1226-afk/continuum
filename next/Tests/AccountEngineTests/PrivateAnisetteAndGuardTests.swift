import AccountEngine
import ContinuumCore
import Foundation
import XCTest

private actor MockAnisetteTransport: PortalHTTPTransport {
    private var nextHeaders: [String: String]

    init(headers: [String: String]) {
        self.nextHeaders = headers
    }

    func setHeaders(_ headers: [String: String]) {
        nextHeaders = headers
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data = try JSONSerialization.data(withJSONObject: nextHeaders)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (data, response)
    }
}

private actor FailingPortalClient: AccountPortalClient {
    var errorToThrow: Error

    init(errorToThrow: Error) {
        self.errorToThrow = errorToThrow
    }

    func signIn(account: AccountRef, consent: AccountMutationConsent, at now: Date) async throws -> AccountSignInResult {
        throw errorToThrow
    }
    func submitTwoFactor(challengeID: String, code: String, at now: Date) async throws -> AccountSessionRef { fatalError("Unused") }
    func fetchTeams(session: AccountSessionRef) async throws -> [TeamRecord] { [] }
    func fetchPortalSnapshot(session: AccountSessionRef, team: String, at now: Date) async throws -> PortalSnapshot { fatalError("Unused") }
    func listCertificates(session: AccountSessionRef, team: String) async throws -> [SigningIdentityRef] { [] }
    func requestCertificate(session: AccountSessionRef, team: String, keyReference: String, consent: AccountMutationConsent) async throws -> SigningIdentityRef { fatalError("Unused") }
    func revokeCertificate(session: AccountSessionRef, team: String, serial: String, consent: AccountMutationConsent) async throws {}
    func registerAppID(session: AccountSessionRef, team: String, identifier: String, name: String, consent: AccountMutationConsent) async throws {}
    func fetchProfile(session: AccountSessionRef, team: String, installedIdentifier: String, devices: [DeviceRecord.ID], consent: AccountMutationConsent) async throws -> ProfileMetadata { fatalError("Unused") }
}

final class PrivateAnisetteAndGuardTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("continuum-anisette-guard-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testPrivateAnisetteConfigValidationAndMacBackendHeaders() async throws {
        // Loopback & RFC 1918 + 64-hex pinned CA accepted.
        let loopback = try PrivateAnisetteConfig(origin: URL(string: "https://127.0.0.1:6969")!)
        XCTAssertEqual(loopback.origin.port, 6969)

        let sha = String(repeating: "a", count: 64)
        let lan = try PrivateAnisetteConfig(origin: URL(string: "https://192.168.1.42:6969")!, pinnedCASHA256: sha, requiresClientIdentity: true)
        XCTAssertEqual(lan.pinnedCASHA256, sha)

        // Public DNS / public IP / missing CA on LAN refused.
        XCTAssertThrowsError(try PrivateAnisetteConfig(origin: URL(string: "https://anisette.example.com:6969")!, pinnedCASHA256: sha))
        XCTAssertThrowsError(try PrivateAnisetteConfig(origin: URL(string: "https://8.8.8.8:6969")!, pinnedCASHA256: sha))
        XCTAssertThrowsError(try PrivateAnisetteConfig(origin: URL(string: "https://192.168.1.42:6969")!, pinnedCASHA256: nil))

        let transport = MockAnisetteTransport(headers: [
            "X-Apple-I-MD": "md",
            "X-Apple-I-MD-M": "mdm",
            "X-Apple-I-MD-RINFO": "17106176",
            "X-MMe-Client-Info": "<MacBookPro18,1> <macOS;15.0;24A335> <com.apple.AuthKit/1>",
        ])
        let server = PrivateAnisetteServer(config: loopback, transport: transport)
        let headers = try await server.headers(at: Self.now)
        XCTAssertEqual(headers["X-Apple-I-MD"], "md")
        XCTAssertNotNil(headers["X-Apple-I-Client-Time"])

        // Windows backend headers must be refused before any sign-in attempt.
        await transport.setHeaders([
            "X-Apple-I-MD": "md",
            "X-Apple-I-MD-M": "mdm",
            "X-Apple-I-MD-RINFO": "17106176",
            "X-MMe-Client-Info": "<PC> <Windows;10.0> <com.apple.AuthKit/1>",
        ])
        do {
            _ = try await server.headers(at: Self.now)
            XCTFail("Expected Windows backend refusal")
        } catch let err as AccountError {
            XCTAssertEqual(err, .portalUnusable)
        }
    }

    func testSignInAttemptGuardEnforcesOneAttemptPerConsentAndBlocksAfterSecondFailure() async throws {
        let dir = try makeTempDir()
        let guardURL = dir.appendingPathComponent("auth-attempt.json")
        let attemptGuard = SignInAttemptGuard(fileURL: guardURL)
        let ledger = AccountLedgerStore(fileURL: dir.appendingPathComponent("account.json"))

        let wrongPassDiag = AccountDiagnostics.classify(
            AccountErrorInput(source: "portal", code: "incorrectcredentials", transactionState: .notDispatched)
        )
        let failingClient = FailingPortalClient(errorToThrow: AccountError.portalRejected(wrongPassDiag))
        let engine = AccountEngine(portalClient: failingClient, ledger: ledger, attemptGuard: attemptGuard)
        let account = AccountRef(id: "acct", displayLabel: "dev@example.com")

        // 1. First confirmed wrong password transitions .ready -> .retry.
        let consent1 = AccountMutationConsent(action: .signIn, summary: "Try 1", ownerConfirmed: true, confirmedAt: Self.now)
        do {
            _ = try await engine.signIn(account: account, consent: consent1, at: Self.now)
            XCTFail("Expected portalRejected")
        } catch is AccountError {}
        let stateAfter1 = try await attemptGuard.currentState()
        XCTAssertEqual(stateAfter1, .retry)

        // Reusing consent1 must fail closed (one attempt per consent).
        do {
            _ = try await engine.signIn(account: account, consent: consent1, at: Self.now.addingTimeInterval(1))
            XCTFail("Expected consentRequired on reused consent")
        } catch let err as AccountError {
            XCTAssertEqual(err, .consentRequired(.signIn))
        }

        // 2. Second failure transitions .retry -> .blocked.
        let consent2 = AccountMutationConsent(action: .signIn, summary: "Try 2", ownerConfirmed: true, confirmedAt: Self.now.addingTimeInterval(2))
        do {
            _ = try await engine.signIn(account: account, consent: consent2, at: Self.now.addingTimeInterval(2))
            XCTFail("Expected portalRejected")
        } catch is AccountError {}
        let stateAfter2 = try await attemptGuard.currentState()
        XCTAssertEqual(stateAfter2, .blocked)

        // 3. Further attempts are blocked until owner clears the guard.
        let consent3 = AccountMutationConsent(action: .signIn, summary: "Try 3", ownerConfirmed: true, confirmedAt: Self.now.addingTimeInterval(3))
        do {
            _ = try await engine.signIn(account: account, consent: consent3, at: Self.now.addingTimeInterval(3))
            XCTFail("Expected signInBlockedUntilReviewed")
        } catch let err as AccountError {
            XCTAssertEqual(err, .signInBlockedUntilReviewed)
        }

        // Corrupt guard file also fails closed.
        try Data("{corrupt".utf8).write(to: guardURL)
        do {
            _ = try await attemptGuard.currentState()
            XCTFail("Expected signInBlockedUntilReviewed on corrupt file")
        } catch let err as AccountError {
            XCTAssertEqual(err, .signInBlockedUntilReviewed)
        }

        // Owner review clears block.
        let resetConsent = AccountMutationConsent(action: .signIn, summary: "Reviewed", ownerConfirmed: true, confirmedAt: Self.now.addingTimeInterval(4))
        try await attemptGuard.clearBlockAfterOwnerReview(consent: resetConsent)
        let resetState = try await attemptGuard.currentState()
        XCTAssertEqual(resetState, .ready)
    }

    func testGuardRestoresReadyOnUserCancelledAndKeepsPendingAcrossTwoFactorRetry() async throws {
        let dir = try makeTempDir()
        let guardURL = dir.appendingPathComponent("guard.json")
        let attemptGuard = SignInAttemptGuard(fileURL: guardURL)
        let ledger = AccountLedgerStore(fileURL: dir.appendingPathComponent("ledger.json"))
        let account = AccountRef(id: "owner@example.com", displayLabel: "Owner")

        actor MockPortal: AccountPortalClient {
            let account: AccountRef
            var cancelNext = true
            var failTwoFactorOnce = true
            init(account: AccountRef) { self.account = account }
            func signIn(account: AccountRef, consent: AccountMutationConsent, at now: Date) async throws -> AccountSignInResult {
                if cancelNext {
                    cancelNext = false
                    throw AccountError.portalRejected(AccountDiagnostics.classify(
                        AccountErrorInput(source: "portal", code: "usercancelled", transactionState: .notDispatched)
                    ))
                }
                return .twoFactorRequired(challengeID: "c1")
            }
            func submitTwoFactor(challengeID: String, code: String, at now: Date) async throws -> AccountSessionRef {
                if failTwoFactorOnce {
                    failTwoFactorOnce = false
                    throw AccountError.twoFactorRequired
                }
                return AccountSessionRef(account: account, sessionID: "s1", issuedAt: now, expiresAt: now.addingTimeInterval(3600))
            }
            func signOut(_ session: AccountSessionRef) async {}
            func fetchTeams(session: AccountSessionRef) async throws -> [TeamRecord] { [] }
            func fetchPortalSnapshot(session: AccountSessionRef, team: String, at now: Date) async throws -> PortalSnapshot {
                PortalSnapshot(team: team, takenAt: now, isComplete: true, identifiers: [], remaining: 10)
            }
            func listCertificates(session: AccountSessionRef, team: String) async throws -> [SigningIdentityRef] { [] }
            func requestCertificate(session: AccountSessionRef, team: String, keyReference: String, consent: AccountMutationConsent) async throws -> SigningIdentityRef { throw AccountError.wrongStep }
            func revokeCertificate(session: AccountSessionRef, team: String, serial: String, consent: AccountMutationConsent) async throws {}
            func registerAppID(session: AccountSessionRef, team: String, identifier: String, name: String, consent: AccountMutationConsent) async throws {}
            func fetchProfile(session: AccountSessionRef, team: String, installedIdentifier: String, devices: [DeviceRecord.ID], consent: AccountMutationConsent) async throws -> ProfileMetadata { throw AccountError.wrongStep }
        }

        let engine = AccountEngine(portalClient: MockPortal(account: account), ledger: ledger, attemptGuard: attemptGuard)
        let consentCancel = AccountMutationConsent(action: .signIn, summary: "Cancel", ownerConfirmed: true, confirmedAt: Self.now)
        do {
            _ = try await engine.signIn(account: account, consent: consentCancel, at: Self.now)
            XCTFail("Expected userCancelled")
        } catch let err as AccountError {
            guard case .portalRejected(let diag) = err else { return XCTFail() }
            XCTAssertEqual(diag.category, .userCancelled)
        }
        let stateAfterCancel = try await attemptGuard.currentState()
        XCTAssertEqual(stateAfterCancel, .ready, "User cancel before send must not burn an attempt")

        let consent2FA = AccountMutationConsent(action: .signIn, summary: "2FA", ownerConfirmed: true, confirmedAt: Self.now.addingTimeInterval(1))
        let step = try await engine.signIn(account: account, consent: consent2FA, at: Self.now.addingTimeInterval(1))
        XCTAssertEqual(step, .twoFactorRequired(challengeID: "c1"))
        do {
            _ = try await engine.submitTwoFactor(challengeID: "c1", code: "000000", at: Self.now.addingTimeInterval(2))
            XCTFail("Expected twoFactorRequired")
        } catch let err as AccountError {
            XCTAssertEqual(err, .twoFactorRequired)
        }
        let stateDuring2FARetry = try await attemptGuard.currentState()
        XCTAssertEqual(stateDuring2FARetry, .pending, "Wrong 2FA code should keep guard pending for retry")

        let session = try await engine.submitTwoFactor(challengeID: "c1", code: "123456", at: Self.now.addingTimeInterval(3))
        XCTAssertEqual(session.sessionID, "s1")
        let finalState = try await attemptGuard.currentState()
        XCTAssertEqual(finalState, .ready)
    }
}
