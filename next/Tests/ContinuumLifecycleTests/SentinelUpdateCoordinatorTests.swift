import AccountEngine
import ContinuumCore
import ContinuumLifecycle
import CryptoKit
import Foundation
import LibraryEngine
import RenewalEngine
import XCTest

private struct MockContainer: ContainerEngineAPI {
    let version: String
    let bundleID: String
    let name: String

    func inspect(_ package: URL) throws -> PackageReport {
        let data = try Data(contentsOf: package)
        let hex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return PackageReport(
            digest: PackageDigest(size: data.count, sha256: hex),
            appFolder: "\(name).app",
            name: name,
            parts: [
                PackageReport.Part(
                    kind: .app,
                    path: "",
                    identifier: bundleID,
                    executable: name,
                    version: version,
                    minimumOS: "16.0",
                    architectures: ["arm64"],
                    encrypted: false,
                    signed: false,
                    entitlementKeys: []
                )
            ],
            notes: []
        )
    }

    func assess(_ report: PackageReport) -> [ExecutionMode: Result<Void, EngineError>] {
        [.native: .success(()), .hosted: .success(())]
    }
}

private struct MockSigner: SigningEngineAPI {
    func plan(_ report: PackageReport, team: String, existing: [String: String]) throws -> [PlannedPart] {
        report.parts.map { part in
            let installed = existing[part.identifier] ?? "\(team).\(part.identifier)"
            return PlannedPart(
                path: part.path,
                originalIdentifier: part.identifier,
                installedIdentifier: installed,
                profile: nil
            )
        }
    }
}

final class SentinelUpdateCoordinatorTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 2_000_000_000)
    private static let ios17 = OperatingSystemVersion(majorVersion: 17, minorVersion: 0, patchVersion: 0)
    private static let sentinelID = "com.continuum.sentinel"

    private func makeSignedFile(
        payload: Data,
        key: Curve25519.Signing.PrivateKey,
        id: String,
        context: Data
    ) throws -> Data {
        let sig = try key.signature(for: context + payload)
        return try JSONEncoder().encode(SignedFile(keyID: id, payload: payload, signature: sig))
    }

    func testEndToEndVerifiedCandidateToInstallPlanAndProvisioningReuse() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Seed LibraryEngine with Sentinel 1.0 + prior installation on device-1
        let catalog = AppCatalogStore(fileURL: dir.appendingPathComponent("catalog.json"))
        let packagesDir = dir.appendingPathComponent("packages", isDirectory: true)
        let v1URL = dir.appendingPathComponent("sentinel-1.0.ipa")
        try Data("sentinel-1.0".utf8).write(to: v1URL)
        let importerV1 = LibraryImporter(
            container: MockContainer(version: "1.0", bundleID: Self.sentinelID, name: "Sentinel"),
            catalog: catalog,
            packagesDirectory: packagesDir
        )
        let (entryV1, _) = try await importerV1.importPackage(at: v1URL, at: Self.now)
        let device = DeviceRecord.ID("device-1")
        let team = "TEAM000001"
        let preservedID = "\(team).\(Self.sentinelID)"
        try await catalog.recordInstallation(
            Installation(
                device: device,
                installedIdentifier: preservedID,
                team: team,
                installedAt: Self.now.addingTimeInterval(-86_400),
                expiresAt: Self.now.addingTimeInterval(6 * 86_400),
                data: .nativeContainer,
                dataEvidence: nil
            ),
            for: entryV1.id,
            at: Self.now
        )

        // 2. Discover, download, and verify Sentinel 1.1 via RenewalEngine
        let rootPriv = Curve25519.Signing.PrivateKey()
        let pubPriv = Curve25519.Signing.PrivateKey()
        let v11Data = Data("sentinel-1.1-verified".utf8)
        let v11URL = dir.appendingPathComponent("sentinel-1.1.ipa")
        try v11Data.write(to: v11URL)
        let digest11 = PackageDigest(size: v11Data.count, sha256: updateHex(SHA256.hash(data: v11Data)))

        let keyPayload = try JSONSerialization.data(withJSONObject: [
            "schema": 1,
            "epoch": 1,
            "releaseFloor": 0,
            "expiresAt": Self.now.addingTimeInterval(3600).timeIntervalSinceReferenceDate,
            "keys": [[
                "id": "p1",
                "publicKey": pubPriv.publicKey.rawRepresentation.base64EncodedString(),
                "channels": ["sentinel-release"],
                "validFrom": Self.now.addingTimeInterval(-60).timeIntervalSinceReferenceDate,
                "validUntil": Self.now.addingTimeInterval(3600).timeIntervalSinceReferenceDate,
            ]],
        ], options: .sortedKeys)
        let keysURL = dir.appendingPathComponent("keys.json")
        try makeSignedFile(payload: keyPayload, key: rootPriv, id: "r1", context: UpdateRoot.context).write(to: keysURL)

        let manifest = UpdateReleaseManifest(
            appIdentifier: Self.sentinelID,
            channel: "sentinel-release",
            sequence: 2,
            version: "1.1",
            build: "11",
            minimumOS: "16.0",
            expiresAt: Self.now.addingTimeInterval(86_400),
            artifact: digest11,
            bundles: [ReleaseBundlePart(path: "", identifier: Self.sentinelID, required: true)],
            notes: ["Sentinel 1.1 self-update"],
            sources: ["continuum": String(repeating: "a", count: 40)]
        )
        let manifestURL = dir.appendingPathComponent("manifest.json")
        try makeSignedFile(payload: try JSONEncoder().encode(manifest), key: pubPriv, id: "p1", context: UpdateTrust.context).write(to: manifestURL)

        let pointerURL = dir.appendingPathComponent("channel.json")
        try JSONEncoder().encode(ChannelFeedPointer(
            appIdentifier: Self.sentinelID,
            channel: "sentinel-release",
            keyListRef: .localFile(keysURL),
            manifestRef: .localFile(manifestURL),
            artifactRef: .localFile(v11URL)
        )).write(to: pointerURL)

        let updateCoordinator = UpdateCoordinator(
            root: UpdateRoot(keys: ["r1": rootPriv.publicKey.rawRepresentation]),
            transport: LocalFixtureTransport(),
            stateStore: UpdateStateStore(fileURL: dir.appendingPathComponent("update-state.json"))
        )
        let feed = try await updateCoordinator.discoverFeed(
            pointerRef: .localFile(pointerURL),
            expectedAppIdentifier: Self.sentinelID,
            expectedChannel: "sentinel-release"
        )
        let outcome = try await updateCoordinator.checkForUpdate(feed: feed, installedSequence: 1, os: Self.ios17, now: Self.now)
        guard case .updateAvailable(let release) = outcome.status else {
            return XCTFail("Expected updateAvailable")
        }
        let candidate = try await updateCoordinator.downloadAndVerify(
            feed: feed,
            release: release,
            stagingDirectory: dir.appendingPathComponent("staging", isDirectory: true),
            os: Self.ios17,
            now: Self.now
        )

        // 3. Configure AccountEngine with an existing valid certificate and App ID
        let account = AccountRef(id: "owner@example.com", displayLabel: "Owner")
        let validCert = SigningIdentityRef(
            team: team,
            certificateSerial: "CERT-1",
            expiresAt: Self.now.addingTimeInterval(30 * 86_400),
            keyReference: "keychain:cert1"
        )
        let mockPortal = MockAccountPortalClient(
            teams: [TeamRecord(id: team, name: "Owner", isFreeAccount: true)],
            registeredAppIDsByTeam: [team: [preservedID]],
            remainingAppIDsByTeam: [team: 9],
            certificatesByTeam: [team: [validCert]]
        )
        let accountEngine = AccountEngine(
            portalClient: mockPortal,
            ledger: AccountLedgerStore(fileURL: dir.appendingPathComponent("ledger.json"))
        )
        let signInResult = try await accountEngine.signIn(
            account: account,
            consent: AccountMutationConsent(action: .signIn, summary: "Sign in", ownerConfirmed: true, confirmedAt: Self.now),
            at: Self.now
        )
        guard case .authenticated(let session) = signInResult else {
            return XCTFail("Expected authenticated session")
        }

        // 4. Run SentinelUpdateCoordinator bridge
        let importerV11 = LibraryImporter(
            container: MockContainer(version: "1.1", bundleID: Self.sentinelID, name: "Sentinel"),
            catalog: catalog,
            packagesDirectory: packagesDir
        )
        let bridge = SentinelUpdateCoordinator(
            planner: SignedUpdatePlanner(importer: importerV11, signer: MockSigner()),
            provisioningFlow: AccountProvisioningFlow(engine: accountEngine)
        )
        let prepared = try await bridge.prepareSelfUpdate(
            candidate: candidate,
            device: device,
            team: team,
            session: session,
            existingIdentity: validCert,
            profileConsent: AccountMutationConsent(action: .provisionProfile, summary: "Refresh profile", ownerConfirmed: true, confirmedAt: Self.now),
            at: Self.now
        )

        XCTAssertEqual(prepared.handoff.receipt.outcome, InstallReceipt.Outcome.notDispatched)
        XCTAssertEqual(prepared.handoff.plan.parts.map { $0.installedIdentifier }, [preservedID])
        XCTAssertTrue(prepared.handoff.plan.replacesExisting)
        guard case .ready(let identity, let profiles, let registeredIDs) = prepared.provisioning else {
            return XCTFail("Expected .ready provisioning outcome, got \(prepared.provisioning)")
        }
        XCTAssertEqual(identity.certificateSerial, "CERT-1")
        XCTAssertEqual(profiles.count, 1)
        XCTAssertTrue(registeredIDs.isEmpty)
    }
}
