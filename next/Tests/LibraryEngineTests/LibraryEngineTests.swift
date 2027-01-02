import ContinuumCore
import CryptoKit
import Foundation
import XCTest
@testable import LibraryEngine

private struct MockContainerEngine: ContainerEngineAPI {
    let version: String
    let bundleID: String
    let name: String
    let supportedNative: Bool

    func inspect(_ package: URL) throws -> PackageReport {
        let data = try Data(contentsOf: package)
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let host = PackageReport.Part(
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
        return PackageReport(
            digest: PackageDigest(size: data.count, sha256: sha),
            appFolder: "\(name).app",
            name: name,
            parts: [host],
            notes: supportedNative ? [] : ["Encrypted fixture"]
        )
    }

    func assess(_ report: PackageReport) -> [ExecutionMode: Result<Void, EngineError>] {
        if supportedNative {
            return [.native: .success(()), .hosted: .success(())]
        }
        let err = EngineError(.container, .unsupported, "App Store encrypted.")
        return [.native: .failure(err), .hosted: .failure(err)]
    }
}

private final class ProgressCollector: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var events: [(Int64, Int64?)] = []

    func add(_ done: Int64, _ total: Int64?) {
        lock.lock()
        events.append((done, total))
        lock.unlock()
    }
}

final class LibraryEngineTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("continuum-library-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - Slice 1: Persistent App Catalog & Shared-Reader Import

    func testImportPersistsReopensAndPreservesIdentityAcrossUpdates() async throws {
        let dir = try makeTempDir()
        let catalogURL = dir.appendingPathComponent("catalog.json")
        let packagesDir = dir.appendingPathComponent("packages", isDirectory: true)
        let srcV1 = dir.appendingPathComponent("sentinel-1.0.ipa")
        let srcV2 = dir.appendingPathComponent("sentinel-1.1.ipa")
        try Data("sentinel-v1-bytes".utf8).write(to: srcV1)
        try Data("sentinel-v2-bytes-longer".utf8).write(to: srcV2)

        let store = AppCatalogStore(fileURL: catalogURL)
        let importerV1 = LibraryImporter(
            container: MockContainerEngine(version: "1.0", bundleID: "com.continuum.sentinel", name: "Sentinel", supportedNative: true),
            catalog: store,
            packagesDirectory: packagesDir
        )
        let (entry1, _) = try await importerV1.importPackage(at: srcV1, origin: .localImport, at: Self.now)
        XCTAssertEqual(entry1.record.version, "1.0")
        XCTAssertEqual(entry1.record.mode, .native)
        XCTAssertNotNil(importerV1.stagedURL(for: entry1))

        // Re-importing identical bytes reuses the existing staged file and preserves logical identity.
        let (entry1Repeat, _) = try await importerV1.importPackage(at: srcV1, origin: .localImport, at: Self.now.addingTimeInterval(10))
        XCTAssertEqual(entry1Repeat.id, entry1.id)
        XCTAssertEqual(entry1Repeat.stagedPackageFilename, entry1.stagedPackageFilename)
        let stagedFiles = try FileManager.default.contentsOfDirectory(atPath: packagesDir.path).filter { $0.hasSuffix(".ipa") }
        XCTAssertEqual(stagedFiles.count, 1, "Identical digest re-import must not duplicate staged package")
        let byDigest = try await store.entry(digest: entry1.record.source)
        XCTAssertEqual(byDigest?.id, entry1.id)

        // Record a device installation & Sentinel data evidence.
        let device = DeviceRecord.ID("dev-1")
        let evidence = DataEvidence(tokenBefore: "tok", countBefore: 1, tokenAfter: "tok", countAfter: 2, readAt: Self.now)
        let install = Installation(device: device, installedIdentifier: "TEAM.com.continuum.sentinel", team: "TEAM", installedAt: Self.now, expiresAt: Self.now.addingTimeInterval(600_000), data: .nativeContainer, dataEvidence: evidence)
        try await store.recordInstallation(install, for: entry1.id, at: Self.now)

        // Reopen catalog from disk via a fresh AppCatalogStore actor and update to 1.1.
        let reopened = AppCatalogStore(fileURL: catalogURL)
        let importerV2 = LibraryImporter(
            container: MockContainerEngine(version: "1.1", bundleID: "com.continuum.sentinel", name: "Sentinel", supportedNative: true),
            catalog: reopened,
            packagesDirectory: packagesDir
        )
        let (entry2, _) = try await importerV2.importPackage(at: srcV2, origin: .signedUpdate(channel: "sentinel-fixture", sequence: 2), at: Self.now.addingTimeInterval(60))
        XCTAssertEqual(entry2.id, entry1.id, "Logical AppRecord.id must stay stable across updates")
        XCTAssertEqual(entry2.record.version, "1.1")
        XCTAssertEqual(entry2.record.installations.count, 1, "Existing installations must be preserved")
        XCTAssertEqual(entry2.record.installations.first?.dataEvidence, evidence)

        let results = try await reopened.entries(matching: "sent")
        XCTAssertEqual(results.count, 1)
    }

    func testUnsupportedPackageAndCorruptCatalogFailClosed() async throws {
        let dir = try makeTempDir()
        let catalogURL = dir.appendingPathComponent("catalog.json")
        let packagesDir = dir.appendingPathComponent("packages", isDirectory: true)
        let ipaURL = dir.appendingPathComponent("encrypted.ipa")
        try Data("enc".utf8).write(to: ipaURL)

        let store = AppCatalogStore(fileURL: catalogURL)
        let importer = LibraryImporter(
            container: MockContainerEngine(version: "1.0", bundleID: "com.example.enc", name: "Enc", supportedNative: false),
            catalog: store,
            packagesDirectory: packagesDir
        )
        do {
            _ = try await importer.importPackage(at: ipaURL, at: Self.now)
            XCTFail("Expected unsupportedPackage")
        } catch let err as LibraryError {
            guard case .unsupportedPackage = err else { return XCTFail("Wrong error: \(err)") }
        }

        // Corrupt catalog file must fail closed (not silently overwrite).
        try Data("{not-valid-json".utf8).write(to: catalogURL)
        do {
            _ = try await store.entries()
            XCTFail("Expected catalogUnreadable")
        } catch let err as LibraryError {
            XCTAssertEqual(err, .catalogUnreadable)
        }
    }

    // MARK: - Slice 2: Repository Parsing & Streaming Download Manager

    func testRepositoryParsingSecurityAndVersionComparison() throws {
        let json = """
        {
          "name": "Fixture Repo",
          "identifier": "com.continuum.fixture",
          "apps": [
            {
              "name": "Sentinel",
              "bundleIdentifier": "com.continuum.sentinel",
              "developerName": "Continuum",
              "versions": [
                {"version": "1.0", "downloadURL": "https://example.com/s-1.0.ipa", "size": 10},
                {"version": "1.10", "downloadURL": "https://example.com/s-1.10.ipa", "size": 20},
                {"version": "1.2", "downloadURL": "http://insecure.example/s-1.2.ipa", "size": 15},
                {"version": "1.3", "downloadURL": "https://user:pass@example.com/s-1.3.ipa", "size": 15}
              ]
            },
            {
              "name": "Duplicate Sentinel",
              "bundleIdentifier": "COM.CONTINUUM.SENTINEL",
              "versions": [
                {"version": "9.9", "downloadURL": "https://example.com/dup.ipa", "size": 10}
              ]
            }
          ]
        }
        """.data(using: .utf8)!

        let catalog = try RepositoryCatalog.parse(data: json)
        XCTAssertEqual(catalog.apps.count, 1, "Duplicate bundleIdentifier must be deduplicated")
        let sentinel = catalog.apps[0]
        XCTAssertEqual(sentinel.versions.map(\.version), ["1.10", "1.0"], "Insecure HTTP & credential URLs rejected; numeric sort puts 1.10 first")

        let installed = CatalogEntry(
            record: AppRecord(name: "Sentinel", bundleIdentifier: "com.continuum.sentinel", version: "1.0", source: PackageDigest(size: 10, sha256: String(repeating: "0", count: 64)), mode: .native),
            origin: .localImport,
            importedAt: Self.now,
            updatedAt: Self.now
        )
        XCTAssertEqual(catalog.availableUpdate(for: installed)?.version, "1.10")
    }

    func testRepositoryDownloadStreamsWithProgressAndRejectsBadHash() async throws {
        let dir = try makeTempDir()
        let fixtureBytes = Data(repeating: 0x3C, count: 96 * 1024)
        let goodSHA = SHA256.hash(data: fixtureBytes).map { String(format: "%02x", $0) }.joined()
        let fixtureURL = dir.appendingPathComponent("sentinel-1.1.ipa")
        try fixtureBytes.write(to: fixtureURL)

        let catalogStore = AppCatalogStore(fileURL: dir.appendingPathComponent("catalog.json"))
        let importer = LibraryImporter(
            container: MockContainerEngine(version: "1.1", bundleID: "com.continuum.sentinel", name: "Sentinel", supportedNative: true),
            catalog: catalogStore,
            packagesDirectory: dir.appendingPathComponent("packages", isDirectory: true)
        )
        let manager = LibraryDownloadManager(
            transport: FixtureLibraryDownloadTransport(),
            stagingDirectory: dir.appendingPathComponent("staging", isDirectory: true),
            importer: importer
        )

        // Hash mismatch fails and leaves nothing in catalog or staging.
        let badVersion = RepositoryAppVersion(version: "1.1", downloadURL: fixtureURL, size: fixtureBytes.count, sha256: String(repeating: "f", count: 64))
        do {
            _ = try await manager.downloadAndImport(version: badVersion, origin: .repository(feedURL: "https://example.com/repo.json", repositoryName: "Fixture"), at: Self.now)
            XCTFail("Expected hashMismatch")
        } catch let err as RepositoryError {
            XCTAssertEqual(err, .hashMismatch)
        }
        let emptyEntries = try await catalogStore.entries()
        XCTAssertTrue(emptyEntries.isEmpty)

        // Good download streams with multiple progress events and imports into catalog.
        let collector = ProgressCollector()
        let goodVersion = RepositoryAppVersion(version: "1.1", downloadURL: fixtureURL, size: fixtureBytes.count, sha256: goodSHA)
        let (entry, _) = try await manager.downloadAndImport(
            version: goodVersion,
            origin: .repository(feedURL: "https://example.com/repo.json", repositoryName: "Fixture"),
            at: Self.now,
            onProgress: { done, total in collector.add(done, total) }
        )
        XCTAssertGreaterThanOrEqual(collector.events.count, 2)
        XCTAssertEqual(collector.events.last?.0, Int64(fixtureBytes.count))
        XCTAssertEqual(entry.record.version, "1.1")
        XCTAssertEqual(entry.record.source.sha256, goodSHA)
    }

    // MARK: - Slice 3: Verified Sentinel Update Handoff to Signing & InstallPlan

    func testSignedUpdateHandoffProducesNotDispatchedInstallPlanAndRejectsMismatches() async throws {
        struct MockSigningEngine: SigningEngineAPI {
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

        let dir = try makeTempDir()
        let v1URL = dir.appendingPathComponent("sentinel-1.0.ipa")
        let v11URL = dir.appendingPathComponent("sentinel-1.1.ipa")
        let v1Bytes = Data("sentinel-1.0-bytes".utf8)
        let v11Bytes = Data("sentinel-1.1-verified-bytes".utf8)
        try v1Bytes.write(to: v1URL)
        try v11Bytes.write(to: v11URL)
        let v11SHA = SHA256.hash(data: v11Bytes).map { String(format: "%02x", $0) }.joined()
        let v11Digest = PackageDigest(size: v11Bytes.count, sha256: v11SHA)

        let store = AppCatalogStore(fileURL: dir.appendingPathComponent("catalog.json"))
        let packagesDir = dir.appendingPathComponent("packages", isDirectory: true)
        let importerV1 = LibraryImporter(
            container: MockContainerEngine(version: "1.0", bundleID: "com.continuum.sentinel", name: "Sentinel", supportedNative: true),
            catalog: store,
            packagesDirectory: packagesDir
        )
        let (entry1, _) = try await importerV1.importPackage(at: v1URL, origin: .localImport, at: Self.now)
        let device = DeviceRecord.ID("iphone-1")
        let evidence = DataEvidence(tokenBefore: "tok", countBefore: 1, tokenAfter: "tok", countAfter: 2, readAt: Self.now)
        let priorInstall = Installation(
            device: device,
            installedIdentifier: "TEAM1.com.continuum.sentinel",
            team: "TEAM1",
            installedAt: Self.now,
            expiresAt: Self.now.addingTimeInterval(600_000),
            data: .nativeContainer,
            dataEvidence: evidence
        )
        try await store.recordInstallation(priorInstall, for: entry1.id, at: Self.now)

        let importerV11 = LibraryImporter(
            container: MockContainerEngine(version: "1.1", bundleID: "com.continuum.sentinel", name: "Sentinel", supportedNative: true),
            catalog: store,
            packagesDirectory: packagesDir
        )
        let planner = SignedUpdatePlanner(importer: importerV11, signer: MockSigningEngine())

        let candidate = SignedUpdatePackage(
            channel: "sentinel-fixture",
            sequence: 2,
            expectedBundleIdentifier: "com.continuum.sentinel",
            expectedDigest: v11Digest,
            stagedArtifactURL: v11URL,
            authenticatedNotes: ["Preserves persistent token"]
        )
        let handoff = try await planner.prepareInstallPlan(
            for: candidate,
            device: device,
            team: "TEAM1",
            at: Self.now.addingTimeInterval(120)
        )

        XCTAssertEqual(handoff.entry.id, entry1.id)
        XCTAssertEqual(handoff.entry.record.version, "1.1")
        XCTAssertEqual(handoff.entry.origin, .signedUpdate(channel: "sentinel-fixture", sequence: 2))
        XCTAssertTrue(handoff.plan.replacesExisting)
        XCTAssertEqual(handoff.plan.source, v11Digest)
        XCTAssertNil(handoff.plan.signedPackage)
        XCTAssertEqual(handoff.plan.parts.first?.installedIdentifier, "TEAM1.com.continuum.sentinel")
        XCTAssertEqual(handoff.receipt.outcome, .notDispatched)
        XCTAssertEqual(handoff.authenticatedNotes, ["Preserves persistent token"])

        // Bundle ID mismatch fails closed and leaves catalog at v1.1.
        let wrongBundleCandidate = SignedUpdatePackage(
            channel: "sentinel-fixture",
            sequence: 2,
            expectedBundleIdentifier: "com.other.app",
            expectedDigest: v11Digest,
            stagedArtifactURL: v11URL
        )
        do {
            _ = try await planner.prepareInstallPlan(for: wrongBundleCandidate, device: device, team: "TEAM1", at: Self.now)
            XCTFail("Expected bundleIdentifierMismatch")
        } catch let err as UpdateHandoffError {
            XCTAssertEqual(err, .bundleIdentifierMismatch(expected: "com.other.app", actual: "com.continuum.sentinel"))
        }

        // Digest mismatch fails closed before catalog mutation.
        let wrongDigestCandidate = SignedUpdatePackage(
            channel: "sentinel-fixture",
            sequence: 3,
            expectedBundleIdentifier: "com.continuum.sentinel",
            expectedDigest: PackageDigest(size: 1, sha256: String(repeating: "a", count: 64)),
            stagedArtifactURL: v11URL
        )
        do {
            _ = try await planner.prepareInstallPlan(for: wrongDigestCandidate, device: device, team: "TEAM1", at: Self.now)
            XCTFail("Expected digestMismatch")
        } catch let err as UpdateHandoffError {
            guard case .digestMismatch = err else { return XCTFail("Wrong error: \(err)") }
        }
        let persisted = try await store.entry(id: entry1.id)
        XCTAssertEqual(persisted?.origin, .signedUpdate(channel: "sentinel-fixture", sequence: 2))
    }

    func testRepositoryStorePersistsReopensAndFailsClosedOnCorruption() async throws {
        let dir = try makeTempDir()
        let repoFile = dir.appendingPathComponent("repositories.json")
        let json = """
        {
          "name": "Saved Repo",
          "identifier": "com.continuum.saved",
          "apps": [
            {
              "name": "Sentinel",
              "bundleIdentifier": "com.continuum.sentinel",
              "versions": [
                {"version": "1.0", "downloadURL": "https://example.com/s.ipa", "size": 10}
              ]
            }
          ]
        }
        """.data(using: .utf8)!
        let catalog = try RepositoryCatalog.parse(data: json, sourceURL: URL(string: "https://example.com/repo.json"))

        let store = RepositoryStore(fileURL: repoFile)
        _ = try await store.upsert(catalog)

        let reopened = RepositoryStore(fileURL: repoFile)
        let loaded = try await reopened.all()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.name, "Saved Repo")

        _ = try await reopened.remove(named: "Saved Repo")
        let afterRemove = try await reopened.all()
        XCTAssertTrue(afterRemove.isEmpty)

        try Data("{corrupt".utf8).write(to: repoFile)
        do {
            _ = try await reopened.all()
            XCTFail("Expected malformedFeed")
        } catch let err as RepositoryError {
            XCTAssertEqual(err, .malformedFeed)
        }
    }

    func testCleanupOrphanedPackagesRemovesUnreferencedFilesOnly() async throws {
        let dir = try makeTempDir()
        let packagesDir = dir.appendingPathComponent("packages", isDirectory: true)
        let store = AppCatalogStore(fileURL: dir.appendingPathComponent("catalog.json"))
        let importer = LibraryImporter(
            container: MockContainerEngine(version: "1.0", bundleID: "com.continuum.sentinel", name: "Sentinel", supportedNative: true),
            catalog: store,
            packagesDirectory: packagesDir
        )

        let ipaURL = dir.appendingPathComponent("sentinel.ipa")
        try Data("active-ipa".utf8).write(to: ipaURL)
        let (entry, _) = try await importer.importPackage(at: ipaURL)
        let activeURL = try XCTUnwrap(importer.stagedURL(for: entry))

        let orphanURL = packagesDir.appendingPathComponent("orphan-leftover.ipa")
        try Data("orphan".utf8).write(to: orphanURL)

        let removed = try await importer.cleanupOrphanedPackages()
        XCTAssertEqual(removed, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanURL.path))
    }
}
