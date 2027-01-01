import AccountEngine
import ContinuumCore
import Foundation
import XCTest

final class AccountProvisioningFlowTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("continuum-provisioning-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeConsent(_ action: AccountMutationAction) -> AccountMutationConsent {
        AccountMutationConsent(
            action: action,
            summary: "Flow test \(action.rawValue)",
            ownerConfirmed: true,
            confirmedAt: Self.now
        )
    }

    private func makeSamplePackage(withExtension: Bool = false) -> (PackageReport, [PlannedPart]) {
        let host = PackageReport.Part(
            kind: .app,
            path: "",
            identifier: "com.continuum.sentinel",
            executable: "Sentinel",
            version: "1.0",
            minimumOS: "16.0",
            architectures: ["arm64"],
            encrypted: false,
            signed: false,
            entitlementKeys: []
        )
        var parts = [host]
        var planned = [
            PlannedPart(path: "", originalIdentifier: host.identifier, installedIdentifier: "MOCKTEAM01.com.continuum.sentinel", profile: nil),
        ]
        if withExtension {
            let widget = PackageReport.Part(
                kind: .appExtension,
                path: "PlugIns/Widget.appex",
                identifier: "com.continuum.sentinel.widget",
                executable: "Widget",
                version: "1.0",
                minimumOS: "16.0",
                architectures: ["arm64"],
                encrypted: false,
                signed: false,
                entitlementKeys: []
            )
            parts.append(widget)
            planned.append(
                PlannedPart(path: widget.path, originalIdentifier: widget.identifier, installedIdentifier: "MOCKTEAM01.com.continuum.sentinel.widget", profile: nil)
            )
        }
        let report = PackageReport(
            digest: PackageDigest(size: 100, sha256: String(repeating: "c", count: 64)),
            appFolder: "Sentinel.app",
            name: "Sentinel",
            parts: parts,
            notes: []
        )
        return (report, planned)
    }

    func testSilentHappyPathReusesExistingValidCertificateAndProvisionsProfiles() async throws {
        let dir = try makeTempDir()
        let ledger = AccountLedgerStore(fileURL: dir.appendingPathComponent("account.json"))
        let existingCert = SigningIdentityRef(
            team: "MOCKTEAM01",
            certificateSerial: "EXISTING01",
            expiresAt: Self.now.addingTimeInterval(5 * 86_400),
            keyReference: "keychain:existing"
        )
        let client = MockAccountPortalClient(
            registeredAppIDsByTeam: ["MOCKTEAM01": ["MOCKTEAM01.com.continuum.sentinel"]],
            remainingAppIDsByTeam: ["MOCKTEAM01": 9],
            certificatesByTeam: ["MOCKTEAM01": [existingCert]]
        )
        let engine = AccountEngine(portalClient: client, ledger: ledger)
        let flow = AccountProvisioningFlow(engine: engine)
        guard case .authenticated(let session) = try await engine.signIn(
            account: AccountRef(id: "acct", displayLabel: "dev@example.com"),
            consent: makeConsent(.signIn),
            at: Self.now
        ) else {
            return XCTFail("Expected session")
        }

        let (report, planned) = makeSamplePackage()
        let outcome = try await flow.prepareProvisioning(
            session: session,
            team: "MOCKTEAM01",
            report: report,
            plannedParts: planned,
            devices: [DeviceRecord.ID("dev-1")],
            profileConsent: makeConsent(.provisionProfile),
            at: Self.now
        )

        guard case .ready(let identity, let profiles, let registeredIDs) = outcome else {
            return XCTFail("Expected .ready, got \(outcome)")
        }
        XCTAssertEqual(identity.certificateSerial, "EXISTING01")
        XCTAssertTrue(registeredIDs.isEmpty)
        XCTAssertEqual(profiles[""]?.applicationIdentifier, "MOCKTEAM01.MOCKTEAM01.com.continuum.sentinel")
        let certCount = try await engine.certificates(session: session, team: "MOCKTEAM01", at: Self.now).count
        XCTAssertEqual(certCount, 1, "Must not create extra certificates when a valid one exists")
    }

    func testMissingOrExpiredCertificateAsksOwnerInsteadOfAutoRevoking() async throws {
        let dir = try makeTempDir()
        let ledger = AccountLedgerStore(fileURL: dir.appendingPathComponent("account.json"))
        let expiredCert = SigningIdentityRef(
            team: "MOCKTEAM01",
            certificateSerial: "EXPIRED01",
            expiresAt: Self.now.addingTimeInterval(-60),
            keyReference: "keychain:expired"
        )
        let client = MockAccountPortalClient(certificatesByTeam: ["MOCKTEAM01": [expiredCert]])
        let engine = AccountEngine(portalClient: client, ledger: ledger)
        let flow = AccountProvisioningFlow(engine: engine)
        guard case .authenticated(let session) = try await engine.signIn(
            account: AccountRef(id: "acct", displayLabel: "dev@example.com"),
            consent: makeConsent(.signIn),
            at: Self.now
        ) else {
            return XCTFail("Expected session")
        }

        let (report, planned) = makeSamplePackage()
        let outcome = try await flow.prepareProvisioning(
            session: session,
            team: "MOCKTEAM01",
            report: report,
            plannedParts: planned,
            devices: [DeviceRecord.ID("dev-1")],
            profileConsent: makeConsent(.provisionProfile),
            at: Self.now
        )
        XCTAssertEqual(outcome, .needsDecision(.noUsableCertificate(existingCount: 1)))
    }

    func testQuotaBlockedSurfacesOptionalExtensionSavingsAndMissingIDsConsent() async throws {
        let dir = try makeTempDir()
        let ledger = AccountLedgerStore(fileURL: dir.appendingPathComponent("account.json"))
        let existingCert = SigningIdentityRef(
            team: "MOCKTEAM01",
            certificateSerial: "EXISTING01",
            expiresAt: Self.now.addingTimeInterval(5 * 86_400),
            keyReference: "keychain:existing"
        )
        let client = MockAccountPortalClient(
            registeredAppIDsByTeam: [:],
            remainingAppIDsByTeam: ["MOCKTEAM01": 1],
            certificatesByTeam: ["MOCKTEAM01": [existingCert]]
        )
        let engine = AccountEngine(portalClient: client, ledger: ledger)
        let flow = AccountProvisioningFlow(engine: engine)
        guard case .authenticated(let session) = try await engine.signIn(
            account: AccountRef(id: "acct", displayLabel: "dev@example.com"),
            consent: makeConsent(.signIn),
            at: Self.now
        ) else {
            return XCTFail("Expected session")
        }

        // 2 parts with 1 remaining ID -> quota blocked, omitting widget saves 1 ID.
        let (reportWithExt, plannedWithExt) = makeSamplePackage(withExtension: true)
        let blocked = try await flow.prepareProvisioning(
            session: session,
            team: "MOCKTEAM01",
            report: reportWithExt,
            plannedParts: plannedWithExt,
            devices: [DeviceRecord.ID("dev-1")],
            profileConsent: makeConsent(.provisionProfile),
            at: Self.now
        )
        guard case .needsDecision(.appIDQuotaBlocked(let needed, let remaining, let optional, let savings)) = blocked else {
            return XCTFail("Expected .appIDQuotaBlocked, got \(blocked)")
        }
        XCTAssertEqual(needed, 2)
        XCTAssertEqual(remaining, 1)
        XCTAssertEqual(optional.count, 1)
        XCTAssertEqual(savings, 1)

        // With 1 part and appIDConsent provided, registers missing App ID and completes.
        let (reportHostOnly, plannedHostOnly) = makeSamplePackage(withExtension: false)
        let ready = try await flow.prepareProvisioning(
            session: session,
            team: "MOCKTEAM01",
            report: reportHostOnly,
            plannedParts: plannedHostOnly,
            devices: [DeviceRecord.ID("dev-1")],
            appIDConsent: makeConsent(.registerAppID),
            profileConsent: makeConsent(.provisionProfile),
            at: Self.now
        )
        guard case .ready(_, _, let registeredIDs) = ready else {
            return XCTFail("Expected .ready, got \(ready)")
        }
        XCTAssertEqual(registeredIDs, ["MOCKTEAM01.com.continuum.sentinel"])
    }

    func testRenewalReusesExistingAppIDAndCertAndRefreshesProfileExpiry() async throws {
        let dir = try makeTempDir()
        let ledger = AccountLedgerStore(fileURL: dir.appendingPathComponent("account.json"))
        let existingCert = SigningIdentityRef(
            team: "MOCKTEAM01",
            certificateSerial: "RENEWCERT01",
            expiresAt: Self.now.addingTimeInterval(30 * 86_400),
            keyReference: "keychain:renew"
        )
        let client = MockAccountPortalClient(
            registeredAppIDsByTeam: ["MOCKTEAM01": ["MOCKTEAM01.com.continuum.sentinel"]],
            remainingAppIDsByTeam: ["MOCKTEAM01": 0],
            certificatesByTeam: ["MOCKTEAM01": [existingCert]]
        )
        let engine = AccountEngine(portalClient: client, ledger: ledger)
        let flow = AccountProvisioningFlow(engine: engine)
        guard case .authenticated(let session) = try await engine.signIn(
            account: AccountRef(id: "acct", displayLabel: "dev@example.com"),
            consent: makeConsent(.signIn),
            at: Self.now
        ) else {
            return XCTFail("Expected session")
        }

        let (report, planned) = makeSamplePackage()
        let existingInstall = Installation(
            device: DeviceRecord.ID("iphone-wireless-1"),
            installedIdentifier: "MOCKTEAM01.com.continuum.sentinel",
            team: "MOCKTEAM01",
            installedAt: Self.now.addingTimeInterval(-6 * 86_400),
            expiresAt: Self.now.addingTimeInterval(86_400),
            data: .nativeContainer
        )

        // Even with 0 remaining App IDs and 3 active apps, renewal succeeds silently.
        let outcome = try await flow.prepareRenewal(
            session: session,
            team: "MOCKTEAM01",
            report: report,
            existingInstallation: existingInstall,
            plannedParts: planned,
            activeHostAppsOnDevice: 3,
            maxActiveAppSlots: 3,
            profileConsent: makeConsent(.provisionProfile),
            at: Self.now
        )
        guard case .ready(let identity, let profiles, let registeredIDs) = outcome else {
            return XCTFail("Expected .ready for renewal, got \(outcome)")
        }
        XCTAssertEqual(identity.certificateSerial, "RENEWCERT01")
        XCTAssertTrue(registeredIDs.isEmpty)
        XCTAssertEqual(profiles[""]?.deviceCount, 1)
    }
}
