// Continuum Next — LibraryUI: Observable view-model for iOS and macOS hosts.
// Depends only on `LibraryEngine` and `ContinuumCore` (zero host-app or engine internals).

import ContinuumCore
import Foundation
import LibraryEngine
import SwiftUI

@MainActor
public final class LibraryViewModel: ObservableObject {
    @Published public private(set) var entries: [CatalogEntry] = []
    @Published public private(set) var repositories: [RepositoryCatalog] = []
    @Published public var searchQuery: String = ""
    @Published public var modeFilter: ExecutionMode? = nil
    @Published public private(set) var activeDownloadFraction: Double? = nil
    @Published public private(set) var isBusy: Bool = false
    @Published public var problemMessage: String? = nil

    public let store: AppCatalogStore
    public let importer: LibraryImporter
    public let downloadManager: LibraryDownloadManager?
    public let repositoryStore: RepositoryStore?

    /// Optional host callback when the user requests signing/installing an entry.
    public var onRequestInstall: ((CatalogEntry) -> Void)?

    public init(
        store: AppCatalogStore,
        importer: LibraryImporter,
        downloadManager: LibraryDownloadManager? = nil,
        repositoryStore: RepositoryStore? = nil,
        onRequestInstall: ((CatalogEntry) -> Void)? = nil
    ) {
        self.store = store
        self.importer = importer
        self.downloadManager = downloadManager
        self.repositoryStore = repositoryStore
        self.onRequestInstall = onRequestInstall
    }

    public var filteredEntries: [CatalogEntry] {
        var result = entries
        if let modeFilter {
            result = result.filter { $0.record.mode == modeFilter }
        }
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let needle = trimmed.lowercased()
            result = result.filter {
                $0.record.name.lowercased().contains(needle)
                    || $0.record.bundleIdentifier.lowercased().contains(needle)
            }
        }
        return result.sorted {
            $0.record.name.localizedCaseInsensitiveCompare($1.record.name) == .orderedAscending
        }
    }

    public func stagedURL(for entry: CatalogEntry) -> URL? {
        importer.stagedURL(for: entry)
    }

    public func reload() async {
        do {
            entries = try await store.entries()
            if let repositoryStore {
                repositories = try await repositoryStore.all()
            }
        } catch {
            problemMessage = describe(error)
        }
    }

    @discardableResult
    public func importPackage(from pickedURL: URL, origin: AppOrigin = .localImport) async -> CatalogEntry? {
        isBusy = true
        defer { isBusy = false }

        let scoped = pickedURL.startAccessingSecurityScopedResource()
        defer { if scoped { pickedURL.stopAccessingSecurityScopedResource() } }

        do {
            let (entry, _) = try await importer.importPackage(at: pickedURL, origin: origin)
            entries = try await store.entries()
            return entry
        } catch {
            problemMessage = describe(error)
            return nil
        }
    }

    public func remove(id: UUID) async {
        do {
            if let existing = try await store.entry(id: id),
               let stagedURL = importer.stagedURL(for: existing) {
                try? FileManager.default.removeItem(at: stagedURL)
            }
            _ = try await store.remove(id: id)
            entries = try await store.entries()
        } catch {
            problemMessage = describe(error)
        }
    }

    @discardableResult
    public func addRepository(
        from data: Data,
        sourceURL: URL? = nil,
        allowLocalFixtureURLs: Bool = false
    ) async -> RepositoryCatalog? {
        do {
            let catalog = try RepositoryCatalog.parse(
                data: data,
                sourceURL: sourceURL,
                allowLocalFixtureURLs: allowLocalFixtureURLs
            )
            try await storeRepository(catalog)
            return catalog
        } catch {
            problemMessage = describe(error)
            return nil
        }
    }

    @discardableResult
    public func addRepository(
        fromURL url: URL,
        allowLocalFixtureURLs: Bool = false
    ) async -> RepositoryCatalog? {
        guard !isBusy else { return nil }
        guard let downloadManager else {
            problemMessage = "Downloads are not configured in this host."
            return nil
        }
        isBusy = true
        problemMessage = nil
        defer { isBusy = false }

        do {
            let catalog = try await downloadManager.fetchRepository(
                from: url,
                allowLocalFixtureURLs: allowLocalFixtureURLs
            )
            try await storeRepository(catalog)
            return catalog
        } catch {
            problemMessage = describe(error)
            return nil
        }
    }

    /// Re-fetches all subscribed repositories that have a refreshable URL.
    /// Preserves existing repositories and catalog entries if any refresh fails.
    public func refreshRepositories(allowLocalFixtureURLs: Bool = false) async {
        guard !isBusy else { return }
        guard let downloadManager else {
            problemMessage = "Downloads are not configured in this host."
            return
        }
        let refreshable = repositories.filter { repo in
            guard let sourceURL = repo.sourceURL else { return false }
            return allowLocalFixtureURLs || !sourceURL.isFileURL
        }
        guard !refreshable.isEmpty else { return }

        isBusy = true
        problemMessage = nil
        defer { isBusy = false }

        var firstError: Error?
        for repo in refreshable {
            guard let sourceURL = repo.sourceURL else { continue }
            do {
                let updated = try await downloadManager.fetchRepository(
                    from: sourceURL,
                    allowLocalFixtureURLs: allowLocalFixtureURLs
                )
                try await storeRepository(updated)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError {
            problemMessage = describe(firstError)
        }
    }

    private func storeRepository(_ catalog: RepositoryCatalog) async throws {
        if let repositoryStore {
            repositories = try await repositoryStore.upsert(catalog)
        } else if let idx = repositories.firstIndex(where: {
            ($0.sourceURL != nil && $0.sourceURL == catalog.sourceURL)
                || ($0.identifier != nil && $0.identifier == catalog.identifier)
                || $0.name.caseInsensitiveCompare(catalog.name) == .orderedSame
        }) {
            repositories[idx] = catalog
        } else {
            repositories.append(catalog)
        }
    }

    /// Records a completed installation after authoritative device readback and refreshes `entries`.
    public func recordInstallation(_ installation: Installation, for appID: UUID, expectedSource: PackageDigest, at now: Date = Date()) async {
        problemMessage = nil
        do {
            try await store.recordInstallation(installation, for: appID, at: now, expectedSource: expectedSource)
            entries = try await store.entries()
        } catch {
            problemMessage = describe(error)
        }
    }

    public func removeRepositories(at offsets: IndexSet) async {
        let names = offsets.map { repositories[$0].name }
        repositories.remove(atOffsets: offsets)
        if let repositoryStore {
            do {
                for name in names {
                    repositories = try await repositoryStore.remove(named: name)
                }
            } catch {
                problemMessage = describe(error)
            }
        }
    }

    public func removeRepository(named name: String) async {
        repositories.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        if let repositoryStore {
            do {
                repositories = try await repositoryStore.remove(named: name)
            } catch {
                problemMessage = describe(error)
            }
        }
    }

    public func availableUpdate(for entry: CatalogEntry) -> (catalog: RepositoryCatalog, version: RepositoryAppVersion)? {
        for repo in repositories {
            if let version = repo.availableUpdate(for: entry) {
                return (repo, version)
            }
        }
        return nil
    }

    @discardableResult
    public func downloadAndImport(version: RepositoryAppVersion, from catalog: RepositoryCatalog) async -> CatalogEntry? {
        guard let downloadManager else {
            problemMessage = "Downloads are not configured in this host."
            return nil
        }
        isBusy = true
        activeDownloadFraction = 0
        defer {
            isBusy = false
            activeDownloadFraction = nil
        }

        let origin = AppOrigin.repository(
            feedURL: catalog.sourceURL?.absoluteString ?? version.downloadURL.absoluteString,
            repositoryName: catalog.name
        )
        do {
            let (entry, _) = try await downloadManager.downloadAndImport(
                version: version,
                origin: origin,
                onProgress: { [weak self] done, total in
                    guard let total, total > 0 else { return }
                    let fraction = min(max(Double(done) / Double(total), 0), 1)
                    Task { @MainActor [weak self] in
                        self?.activeDownloadFraction = fraction
                    }
                }
            )
            entries = try await store.entries()
            return entry
        } catch {
            problemMessage = describe(error)
            return nil
        }
    }

    private func describe(_ error: Error) -> String {
        if let engineError = error as? EngineError {
            return engineError.message
        }
        if let libError = error as? LibraryError {
            switch libError {
            case .catalogUnreadable:
                return "Your app catalog could not be read and was left untouched."
            case .catalogTooLarge:
                return "The app catalog exceeds the supported size limit."
            case .appNotFound:
                return "That app is no longer in the catalog."
            case .packageUnreadable:
                return "The selected package file could not be read."
            case .packageChangedDuringImport:
                return "The package file changed while importing."
            case .unsupportedPackage(let reason):
                return reason
            case .fileAlreadyExists, .ioFailure:
                return "Could not save the package into private library storage."
            }
        }
        if let repoError = error as? RepositoryError {
            switch repoError {
            case .feedTooLarge:
                return "Repository feed exceeds the 2 MiB limit."
            case .malformedFeed:
                return "Repository feed JSON is invalid."
            case .insecureURL, .invalidURL:
                return "Repository URLs must use HTTPS without embedded credentials."
            case .downloadFailed:
                return "The package download failed."
            case .sizeMismatch:
                return "Downloaded package size did not match the repository listing."
            case .hashMismatch:
                return "Downloaded package fingerprint did not match the expected SHA-256."
            case .fileAlreadyExists, .ioFailure:
                return "Could not write the downloaded package."
            }
        }
        return "The operation could not be completed."
    }
}
