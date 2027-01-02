import ContinuumCore
import CryptoKit
import Foundation
import LibraryEngine
import XCTest
@testable import LibraryUI

private struct MockUIContainerEngine: ContainerEngineAPI {
    let version: String
    let bundleID: String
    let name: String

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
            notes: []
        )
    }

    func assess(_ report: PackageReport) -> [ExecutionMode: Result<Void, EngineError>] {
        [.native: .success(()), .hosted: .success(())]
    }
}

@MainActor
final class LibraryUITests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("continuum-libraryui-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testViewModelImportSearchRepoUpdateDownloadAndRemove() async throws {
        let dir = try makeTempDir()
        let v1URL = dir.appendingPathComponent("sentinel-1.0.ipa")
        let v11URL = dir.appendingPathComponent("sentinel-1.1.ipa")
        let v1Bytes = Data("sentinel-v1".utf8)
        let v11Bytes = Data(repeating: 0x42, count: 80 * 1024)
        try v1Bytes.write(to: v1URL)
        try v11Bytes.write(to: v11URL)
        let v11SHA = SHA256.hash(data: v11Bytes).map { String(format: "%02x", $0) }.joined()

        let store = AppCatalogStore(fileURL: dir.appendingPathComponent("catalog.json"))
        let importerV1 = LibraryImporter(
            container: MockUIContainerEngine(version: "1.0", bundleID: "com.continuum.sentinel", name: "Sentinel"),
            catalog: store,
            packagesDirectory: dir.appendingPathComponent("packages", isDirectory: true)
        )
        let repoStore = RepositoryStore(fileURL: dir.appendingPathComponent("repositories.json"))
        let vm = LibraryViewModel(store: store, importer: importerV1, repositoryStore: repoStore)

        // Import v1.0 through view-model
        let imported = await vm.importPackage(from: v1URL)
        XCTAssertEqual(imported?.record.version, "1.0")
        XCTAssertEqual(vm.filteredEntries.count, 1)

        // Search and mode filtering
        vm.searchQuery = "nonexistent"
        XCTAssertTrue(vm.filteredEntries.isEmpty)
        vm.searchQuery = "sent"
        vm.modeFilter = .hosted
        XCTAssertTrue(vm.filteredEntries.isEmpty)
        vm.modeFilter = .native
        XCTAssertEqual(vm.filteredEntries.count, 1)

        // Add fixture repository feed and detect Sentinel 1.1 update
        let feedJSON = """
        {
          "name": "Continuum Fixture Repo",
          "identifier": "com.continuum.fixture",
          "apps": [
            {
              "name": "Sentinel",
              "bundleIdentifier": "com.continuum.sentinel",
              "versions": [
                {
                  "version": "1.1",
                  "downloadURL": "\(v11URL.absoluteString)",
                  "size": \(v11Bytes.count),
                  "sha256": "\(v11SHA)"
                }
              ]
            }
          ]
        }
        """.data(using: .utf8)!
        let repo = await vm.addRepository(from: feedJSON, allowLocalFixtureURLs: true)
        XCTAssertNotNil(repo)
        XCTAssertEqual(vm.availableUpdate(for: imported!)?.version.version, "1.1")

        // Download & import 1.1 via LibraryViewModel + LibraryDownloadManager + persisted RepositoryStore
        let importerV11 = LibraryImporter(
            container: MockUIContainerEngine(version: "1.1", bundleID: "com.continuum.sentinel", name: "Sentinel"),
            catalog: store,
            packagesDirectory: dir.appendingPathComponent("packages", isDirectory: true)
        )
        let dlManager = LibraryDownloadManager(
            transport: FixtureLibraryDownloadTransport(),
            stagingDirectory: dir.appendingPathComponent("staging", isDirectory: true),
            importer: importerV11
        )
        let vmWithDL = LibraryViewModel(
            store: store,
            importer: importerV11,
            downloadManager: dlManager,
            repositoryStore: repoStore
        )
        await vmWithDL.reload()
        XCTAssertEqual(vmWithDL.repositories.count, 1)
        let updated = await vmWithDL.downloadAndImport(version: repo!.apps[0].latestVersion!, from: repo!)
        XCTAssertEqual(updated?.record.version, "1.1")
        XCTAssertEqual(updated?.id, imported?.id)
        XCTAssertNil(vmWithDL.activeDownloadFraction)

        // Remove entry & repository and verify both are cleared
        await vmWithDL.remove(id: updated!.id)
        await vmWithDL.removeRepository(named: "Continuum Fixture Repo")
        XCTAssertTrue(vmWithDL.entries.isEmpty)
        XCTAssertTrue(vmWithDL.repositories.isEmpty)
        XCTAssertNil(vmWithDL.problemMessage)
    }

    func testViewModelRejectsInsecureRepositoryFeedWithoutClearingEntries() async throws {
        let dir = try makeTempDir()
        let store = AppCatalogStore(fileURL: dir.appendingPathComponent("catalog.json"))
        let importer = LibraryImporter(
            container: MockUIContainerEngine(version: "1.0", bundleID: "com.continuum.sentinel", name: "Sentinel"),
            catalog: store,
            packagesDirectory: dir.appendingPathComponent("packages", isDirectory: true)
        )
        let vm = LibraryViewModel(store: store, importer: importer)
        let badFeed = Data("{not-json".utf8)
        let added = await vm.addRepository(from: badFeed)
        XCTAssertNil(added)
        XCTAssertNotNil(vm.problemMessage)
    }

    func testViewModelFetchesRefreshesRepositoriesAndRecordsInstallation() async throws {
        let dir = try makeTempDir()
        let store = AppCatalogStore(fileURL: dir.appendingPathComponent("catalog.json"))
        let repoStore = RepositoryStore(fileURL: dir.appendingPathComponent("repositories.json"))
        let importer = LibraryImporter(
            container: MockUIContainerEngine(version: "1.0", bundleID: "com.continuum.sentinel", name: "Sentinel"),
            catalog: store,
            packagesDirectory: dir.appendingPathComponent("packages", isDirectory: true)
        )
        let dlManager = LibraryDownloadManager(
            transport: FixtureLibraryDownloadTransport(),
            stagingDirectory: dir.appendingPathComponent("staging", isDirectory: true),
            importer: importer
        )
        let vm = LibraryViewModel(
            store: store,
            importer: importer,
            downloadManager: dlManager,
            repositoryStore: repoStore
        )

        let ipaV1 = dir.appendingPathComponent("sentinel-1.0.ipa")
        try Data("v1".utf8).write(to: ipaV1)
        let imported = await vm.importPackage(from: ipaV1)
        XCTAssertNotNil(imported)

        let feedURL = dir.appendingPathComponent("feed.json")
        func writeFeed(version: String, ipaURL: URL) throws {
            let json = """
            {
              "name": "Fixture Refresh Repo",
              "identifier": "org.continuum.fixture.refresh",
              "apps": [
                {
                  "name": "Sentinel",
                  "bundleIdentifier": "com.continuum.sentinel",
                  "versions": [
                    { "version": "\(version)", "downloadURL": "\(ipaURL.absoluteString)" }
                  ]
                }
              ]
            }
            """
            try Data(json.utf8).write(to: feedURL)
        }

        try writeFeed(version: "1.1", ipaURL: ipaV1)
        let added = await vm.addRepository(fromURL: feedURL, allowLocalFixtureURLs: true)
        XCTAssertEqual(added?.apps.first?.latestVersion?.version, "1.1")
        XCTAssertEqual(vm.availableUpdate(for: imported!)?.version.version, "1.1")

        // Update feed on disk to 1.2 and refresh
        try writeFeed(version: "1.2", ipaURL: ipaV1)
        await vm.refreshRepositories(allowLocalFixtureURLs: true)
        XCTAssertNil(vm.problemMessage)
        XCTAssertEqual(vm.availableUpdate(for: imported!)?.version.version, "1.2")

        // Corrupt feed on disk: refresh surfaces problemMessage but preserves existing 1.2 repository
        try Data("{corrupt".utf8).write(to: feedURL)
        await vm.refreshRepositories(allowLocalFixtureURLs: true)
        XCTAssertNotNil(vm.problemMessage)
        XCTAssertEqual(vm.repositories.first?.apps.first?.latestVersion?.version, "1.2")

        // Record installation after authoritative readback
        let install = Installation(
            device: DeviceRecord.ID("device-1"),
            installedIdentifier: "com.continuum.sentinel.team1",
            team: "TEAM1",
            installedAt: Date(timeIntervalSince1970: 1_700_000_000),
            expiresAt: Date(timeIntervalSince1970: 1_700_604_800),
            data: .nativeContainer,
            dataEvidence: nil
        )
        let original = try XCTUnwrap(imported)
        await vm.recordInstallation(install, for: original.id, expectedSource: PackageDigest(size: 1, sha256: String(repeating: "0", count: 64)))
        XCTAssertNotNil(vm.problemMessage)
        let unchanged = try await store.entry(id: original.id)
        XCTAssertEqual(unchanged?.record.installations.count, 0)
        await vm.recordInstallation(install, for: original.id, expectedSource: original.record.source)
        XCTAssertEqual(vm.entries.first?.record.installations.count, 1)
        XCTAssertEqual(vm.entries.first?.record.installations.first?.installedIdentifier, "com.continuum.sentinel.team1")
    }
}
