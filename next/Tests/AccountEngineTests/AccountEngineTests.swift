import ContinuumCore
import Foundation
import XCTest
@testable import AccountEngine

final class AccountEngineTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("continuum-account-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeConsent(_ action: AccountMutationAction, confirmed: Bool = true) -> AccountMutationConsent {
        AccountMutationConsent(
            action: action,
            summary: "Test \(action.rawValue)",
            ownerConfirmed: confirmed,
            confirmedAt: Self.now
        )
    }

    func testConsentGateRefusesUnconfirmedMutations() async throws {
        let dir = try makeTempDir()
        let ledger = AccountLedgerStore(fileURL: dir.appendingPathComponent("account.json"))
        let client = MockAccountPortalClient()
        let engine = AccountEngine(portalClient: client, ledger: ledger)
        let account = AccountRef(id: "acct-1", displayLabel: "fixture@example.com")

        do {
            _ = try await engine.signIn(account: account, consent: makeConsent(.signIn, confirmed: false))
            XCTFail("Expected consentRequired")
        } catch let err as AccountError {
            XCTAssertEqual(err, .consentRequired(.signIn))
        }

        // Action mismatch also fails closed.
        do {
            _ = try await engine.signIn(account: account, consent: makeConsent(.createCertificate, confirmed: true))
            XCTFail("Expected consentRequired")
        } catch let err as AccountError {
            XCTAssertEqual(err, .consentRequired(.signIn))
        }
    }

    func testMockTwoFactorSignInCertificateAndProfileFlow() async throws {
        let dir = try makeTempDir()
        let ledger = AccountLedgerStore(fileURL: dir.appendingPathComponent("account.json"))
        let client = MockAccountPortalClient()
        await client.setRequiresTwoFactor(true, code: "654321")
        let engine = AccountEngine(portalClient: client, ledger: ledger)
        let account = AccountRef(id: "acct-1", displayLabel: "fixture@example.com")

        let challenge = try await engine.signIn(account: account, consent: makeConsent(.signIn), at: Self.now)
        guard case .twoFactorRequired(let challengeID) = challenge else {
            return XCTFail("Expected twoFactorRequired")
        }

        let session = try await engine.submitTwoFactor(challengeID: challengeID, code: "654321", at: Self.now)
        let teams = try await engine.teams(session: session, at: Self.now)
        XCTAssertEqual(teams.map(\.id), ["MOCKTEAM01"])

        let cert = try await engine.createCertificate(
            session: session,
            team: "MOCKTEAM01",
            keyReference: "keychain:mock-cert",
            consent: makeConsent(.createCertificate),
            at: Self.now
        )
        XCTAssertEqual(cert.team, "MOCKTEAM01")

        let profile = try await engine.profile(
            session: session,
            team: "MOCKTEAM01",
            installedIdentifier: "MOCKTEAM01.com.continuum.sentinel",
            devices: [DeviceRecord.ID("dev-1")],
            consent: makeConsent(.provisionProfile),
            at: Self.now
        )
        XCTAssertEqual(profile.certificateSerials, [cert.certificateSerial])
        XCTAssertEqual(profile.deviceCount, 1)

        try await engine.revokeCertificate(
            session: session,
            team: "MOCKTEAM01",
            serial: cert.certificateSerial,
            consent: makeConsent(.revokeCertificate),
            at: Self.now
        )
        let remainingCerts = try await engine.certificates(session: session, team: "MOCKTEAM01", at: Self.now)
        XCTAssertTrue(remainingCerts.isEmpty)
    }

    func testLedgerBlocksRetryOnUncertainTimeoutAndSettlesOnNewerSnapshot() async throws {
        let dir = try makeTempDir()
        let ledger = AccountLedgerStore(fileURL: dir.appendingPathComponent("account.json"))
        let client = MockAccountPortalClient()
        let engine = AccountEngine(portalClient: client, ledger: ledger)
        let account = AccountRef(id: "acct-1", displayLabel: "fixture@example.com")
        guard case .authenticated(let session) = try await engine.signIn(account: account, consent: makeConsent(.signIn), at: Self.now) else {
            return XCTFail("Expected authenticated session")
        }

        let part = PlannedPart(
            path: "",
            originalIdentifier: "com.continuum.sentinel",
            installedIdentifier: "MOCKTEAM01.com.continuum.sentinel",
            profile: nil
        )

        // Uncertain timeout records .unknown in ledger and refuses automatic re-registration.
        await client.setNextRegistrationFailure(.uncertainTimeout)
        do {
            _ = try await engine.ensureAppIDsRegistered(
                session: session,
                team: "MOCKTEAM01",
                plannedParts: [part],
                consent: makeConsent(.registerAppID),
                at: Self.now
            )
            XCTFail("Expected portalRejected")
        } catch let err as AccountError {
            guard case .portalRejected(let diag) = err else { return XCTFail("Wrong error: \(err)") }
            XCTAssertEqual(diag.category, .ambiguousTransaction)
            XCTAssertEqual(diag.retrySafety, .neverAutoRetry)
        }

        let open = try await ledger.openRequests()
        XCTAssertEqual(open.count, 1)
        XCTAssertEqual(open.first?.state, .unknown)

        // Attempting to register again while .unknown is open must fail with .wrongStep.
        do {
            _ = try await engine.ensureAppIDsRegistered(
                session: session,
                team: "MOCKTEAM01",
                plannedParts: [part],
                consent: makeConsent(.registerAppID),
                at: Self.now.addingTimeInterval(30)
            )
            XCTFail("Expected wrongStep while request is .unknown")
        } catch let err as AccountError {
            XCTAssertEqual(err, .wrongStep)
        }

        // Reopen ledger from disk and verify .unknown survived; settle when a newer snapshot includes it.
        let reopened = AccountLedgerStore(fileURL: dir.appendingPathComponent("account.json"))
        let reopenedOpen = try await reopened.openRequests()
        XCTAssertEqual(reopenedOpen.count, 1)

        let newerSnapshot = PortalSnapshot(
            team: "MOCKTEAM01",
            takenAt: Self.now.addingTimeInterval(60),
            isComplete: true,
            identifiers: ["MOCKTEAM01.com.continuum.sentinel"],
            remaining: 9
        )
        let settled = try await reopened.checkRequests(portal: newerSnapshot, at: Self.now.addingTimeInterval(65))
        XCTAssertEqual(settled, ["MOCKTEAM01.com.continuum.sentinel"])
        let remainingOpen = try await reopened.openRequests()
        XCTAssertTrue(remainingOpen.isEmpty)
    }

    func testBudgetEstimatorAccountsForOptionalExtensionsAndUnsettledRequests() {
        let host = PackageReport.Part(
            kind: .app,
            path: "",
            identifier: "com.continuum.app",
            executable: "Continuum",
            version: "1.0",
            minimumOS: "16.0",
            architectures: ["arm64"],
            encrypted: false,
            signed: false,
            entitlementKeys: []
        )
        let widget = PackageReport.Part(
            kind: .appExtension,
            path: "PlugIns/Widget.appex",
            identifier: "com.continuum.app.widget",
            executable: "Widget",
            version: "1.0",
            minimumOS: "16.0",
            architectures: ["arm64"],
            encrypted: false,
            signed: false,
            entitlementKeys: []
        )
        let report = PackageReport(
            digest: PackageDigest(size: 100, sha256: String(repeating: "a", count: 64)),
            appFolder: "Continuum.app",
            name: "Continuum",
            parts: [host, widget],
            notes: []
        )
        let planned = [
            PlannedPart(path: "", originalIdentifier: host.identifier, installedIdentifier: "T1.com.continuum.app", profile: nil),
            PlannedPart(path: widget.path, originalIdentifier: widget.identifier, installedIdentifier: "T1.com.continuum.app.widget", profile: nil),
        ]
        let portal = PortalSnapshot(team: "T1", takenAt: Self.now, isComplete: true, identifiers: [], remaining: 1)

        // With 0 pending requests, 2 IDs needed vs 1 remaining -> blocked, omitting widget saves 1 ID.
        let blocked = AppIDBudgetEstimator.estimate(AppIDBudgetRequest(
            team: "T1",
            report: report,
            plannedParts: planned,
            portal: portal,
            pendingRequests: [],
            now: Self.now
        ))
        guard case .blockedInsufficientAppIDs(let needed, let remaining, let optional) = blocked.status else {
            return XCTFail("Expected blockedInsufficientAppIDs")
        }
        XCTAssertEqual(needed, 2)
        XCTAssertEqual(remaining, 1)
        XCTAssertEqual(optional.count, 1)
        XCTAssertEqual(blocked.potentialAppIDSavingsIfOptionalOmitted, 1)

        // If the widget ID is already held by an unsettled pending request, omitting it cannot free capacity now.
        let pendingWidget = AppIDRequest(team: "T1", identifier: "T1.com.continuum.app.widget", askedAt: Self.now, state: .notSent)
        let withPending = AppIDBudgetEstimator.estimate(AppIDBudgetRequest(
            team: "T1",
            report: report,
            plannedParts: planned,
            portal: portal,
            pendingRequests: [pendingWidget],
            now: Self.now
        ))
        XCTAssertEqual(withPending.potentialAppIDSavingsIfOptionalOmitted, 0)
    }

    func testDiagnosticsAllowlistAndUncertaintyOverride() {
        let unknownSource = AccountDiagnostics.classify(
            AccountErrorInput(source: "raw-server", code: "maximumappidlimitreached", transactionState: .notDispatched)
        )
        XCTAssertEqual(unknownSource.category, .unknown)
        XCTAssertEqual(unknownSource.retrySafety, .neverAutoRetry)
        XCTAssertNil(unknownSource.typedCode)

        let uncertainCancel = AccountDiagnostics.classify(
            AccountErrorInput(source: "portal", code: "usercancelled", transactionState: .dispatchedOrUncertain)
        )
        XCTAssertEqual(uncertainCancel.category, .ambiguousTransaction)
        XCTAssertEqual(uncertainCancel.retrySafety, .neverAutoRetry)
    }

    func testExpiredSessionAndStalePortalSnapshotFailClosed() async throws {
        let dir = try makeTempDir()
        let ledger = AccountLedgerStore(fileURL: dir.appendingPathComponent("account.json"))
        let client = MockAccountPortalClient()
        let engine = AccountEngine(portalClient: client, ledger: ledger)
        let expired = AccountSessionRef(
            account: AccountRef(id: "acct-1", displayLabel: "fixture@example.com"),
            sessionID: "expired-1",
            issuedAt: Self.now.addingTimeInterval(-7200),
            expiresAt: Self.now.addingTimeInterval(-10)
        )

        do {
            _ = try await engine.portalSnapshot(session: expired, team: "MOCKTEAM01", at: Self.now)
            XCTFail("Expected sessionExpired")
        } catch let err as AccountError {
            XCTAssertEqual(err, .sessionExpired)
        }

        let valid = AccountSessionRef(
            account: AccountRef(id: "acct-1", displayLabel: "fixture@example.com"),
            sessionID: "valid-1",
            issuedAt: Self.now.addingTimeInterval(-60),
            expiresAt: Self.now.addingTimeInterval(3600)
        )
        await client.advanceSnapshotClock(by: -400)
        let part = PlannedPart(
            path: "",
            originalIdentifier: "com.continuum.sentinel",
            installedIdentifier: "MOCKTEAM01.com.continuum.sentinel",
            profile: nil
        )
        do {
            _ = try await engine.ensureAppIDsRegistered(
                session: valid,
                team: "MOCKTEAM01",
                plannedParts: [part],
                consent: makeConsent(.registerAppID),
                at: Self.now
            )
            XCTFail("Expected portalUnusable for stale snapshot")
        } catch let err as AccountError {
            XCTAssertEqual(err, .portalUnusable)
        }
    }

    func testNotSentAppIDFailureMarksNotSentAndAllowsLaterRegistration() async throws {
        let dir = try makeTempDir()
        let ledger = AccountLedgerStore(fileURL: dir.appendingPathComponent("account.json"))
        let client = MockAccountPortalClient()
        let engine = AccountEngine(portalClient: client, ledger: ledger)
        let account = AccountRef(id: "acct-1", displayLabel: "fixture@example.com")
        guard case .authenticated(let session) = try await engine.signIn(account: account, consent: makeConsent(.signIn), at: Self.now) else {
            return XCTFail("Expected authenticated session")
        }

        let part = PlannedPart(
            path: "",
            originalIdentifier: "com.continuum.sentinel",
            installedIdentifier: "MOCKTEAM01.com.continuum.sentinel",
            profile: nil
        )
        await client.setNextRegistrationFailure(.notSent)

        do {
            _ = try await engine.ensureAppIDsRegistered(
                session: session,
                team: "MOCKTEAM01",
                plannedParts: [part],
                consent: makeConsent(.registerAppID),
                at: Self.now
            )
            XCTFail("Expected AppIDRequestNotSent")
        } catch is AppIDRequestNotSent {
            // Expected when guaranteed never dispatched.
        }

        let open = try await ledger.openRequests()
        XCTAssertTrue(open.isEmpty, ".notSent must not block as .unknown")
        let all = try await ledger.allRequests()
        XCTAssertEqual(all.first?.state, .notSent)

        // Retrying after a guaranteed notSent succeeds once portal responds.
        let registered = try await engine.ensureAppIDsRegistered(
            session: session,
            team: "MOCKTEAM01",
            plannedParts: [part],
            consent: makeConsent(.registerAppID),
            at: Self.now.addingTimeInterval(15)
        )
        XCTAssertEqual(registered, ["MOCKTEAM01.com.continuum.sentinel"])
    }

    func testBudgetEstimatorSlotLimitAndDeduplication() {
        let host = PackageReport.Part(
            kind: .app,
            path: "",
            identifier: "com.continuum.app",
            executable: "Continuum",
            version: "1.0",
            minimumOS: "16.0",
            architectures: ["arm64"],
            encrypted: false,
            signed: false,
            entitlementKeys: []
        )
        let report = PackageReport(
            digest: PackageDigest(size: 100, sha256: String(repeating: "b", count: 64)),
            appFolder: "Continuum.app",
            name: "Continuum",
            parts: [host],
            notes: []
        )
        let duplicateParts = [
            PlannedPart(path: "", originalIdentifier: host.identifier, installedIdentifier: "T1.com.continuum.app", profile: nil),
            PlannedPart(path: "PlugIns/Helper.appex", originalIdentifier: "com.continuum.helper", installedIdentifier: "t1.com.continuum.app", profile: nil),
        ]
        let portal = PortalSnapshot(team: "T1", takenAt: Self.now, isComplete: true, identifiers: [], remaining: 5)

        let slotBlocked = AppIDBudgetEstimator.estimate(AppIDBudgetRequest(
            team: "T1",
            report: report,
            plannedParts: duplicateParts,
            isReplacement: false,
            activeHostAppsOnDevice: 3,
            maxActiveAppSlots: 3,
            portal: portal,
            now: Self.now
        ))
        XCTAssertEqual(slotBlocked.status, .blockedActiveAppSlotLimit(neededSlots: 4, maxSlots: 3))
        XCTAssertEqual(slotBlocked.totalDistinctIDs, 1)
    }
}
