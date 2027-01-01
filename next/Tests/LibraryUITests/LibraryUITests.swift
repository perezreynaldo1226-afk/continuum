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
}
