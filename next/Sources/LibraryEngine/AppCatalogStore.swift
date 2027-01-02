// Continuum Next — LibraryEngine Slice 1: Persistent app catalog & shared-reader importer.
//
// Owns logical app records (`ContinuumCore.AppRecord`), source provenance, version state,
// and private staged package copies. Reuses `ContainerEngineAPI` for inspection/assessment
// (no duplicate ZIP/IPA reader here).

import ContinuumCore
import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum LibraryError: Error, Equatable, Sendable {
    case catalogUnreadable
    case catalogTooLarge
    case appNotFound(UUID)
    case packageUnreadable
    case packageChangedDuringImport
    case unsupportedPackage(String)
    case fileAlreadyExists
    case ioFailure
}

/// Where an imported app version came from.
/// Note: Third-party repositories are untrusted discovery feeds, distinct from
/// Continuum/Sentinel publisher-signed update channels (verified by `RenewalEngine`).
public enum AppOrigin: Codable, Equatable, Sendable {
    case localImport
    case repository(feedURL: String, repositoryName: String?)
    case signedUpdate(channel: String, sequence: Int)
}

/// One cataloged app with stable logical identity (`record.id`), origin metadata,
/// and optional relative path to its privately staged source package.
public struct CatalogEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID { record.id }
    public var record: AppRecord
    public var origin: AppOrigin
    public var importedAt: Date
    public var updatedAt: Date
    /// Relative to the library's `packages/` directory (never an arbitrary absolute path).
    public var stagedPackageFilename: String?
    public var compatibilityNotes: [String]

    public init(
        record: AppRecord,
        origin: AppOrigin,
        importedAt: Date,
        updatedAt: Date,
        stagedPackageFilename: String? = nil,
        compatibilityNotes: [String] = []
    ) {
        self.record = record
        self.origin = origin
        self.importedAt = importedAt
        self.updatedAt = updatedAt
        self.stagedPackageFilename = stagedPackageFilename
        self.compatibilityNotes = compatibilityNotes
    }
}

/// Durable file-backed app catalog actor. Fails closed on corrupt/unreadable files
/// (never silently overwrites existing user catalog state).
public actor AppCatalogStore {
    private struct CatalogFile: Codable {
        var schema = ContractVersion.current
        var entries: [CatalogEntry] = []
    }

    public static let maxBytes = 4 * 1024 * 1024
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    private func load() throws -> CatalogFile {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return CatalogFile() }
        let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw LibraryError.catalogUnreadable }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1 else {
            throw LibraryError.catalogUnreadable
        }
        guard info.st_size >= 0, info.st_size <= off_t(Self.maxBytes) else {
            throw LibraryError.catalogTooLarge
        }

        let expected = Int(info.st_size)
        var data = Data()
        data.reserveCapacity(expected)
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count < expected {
            let toRead = min(buffer.count, expected - data.count)
            let count = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, toRead, off_t(data.count)) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw LibraryError.catalogUnreadable }
            data.append(contentsOf: buffer[..<count])
        }

        guard let decoded = try? JSONDecoder().decode(CatalogFile.self, from: data),
              decoded.schema == ContractVersion.current else {
            throw LibraryError.catalogUnreadable
        }
        return decoded
    }

    private func save(_ file: CatalogFile) throws {
        let data = try JSONEncoder().encode(file)
        guard data.count <= Self.maxBytes else { throw LibraryError.catalogTooLarge }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: fileURL, options: .atomic)
        #endif
    }

    public func entries(matching query: String? = nil, mode: ExecutionMode? = nil) throws -> [CatalogEntry] {
        var result = try load().entries
        if let mode {
            result = result.filter { $0.record.mode == mode }
        }
        if let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            let needle = trimmed.lowercased()
            result = result.filter {
                $0.record.name.lowercased().contains(needle)
                    || $0.record.bundleIdentifier.lowercased().contains(needle)
            }
        }
        return result.sorted { $0.record.name.localizedCaseInsensitiveCompare($1.record.name) == .orderedAscending }
    }

    public func entry(id: UUID) throws -> CatalogEntry? {
        try load().entries.first { $0.record.id == id }
    }

    public func entry(bundleIdentifier: String) throws -> CatalogEntry? {
        let lower = bundleIdentifier.lowercased()
        return try load().entries.first { $0.record.bundleIdentifier.lowercased() == lower }
    }

    public func entry(digest: PackageDigest) throws -> CatalogEntry? {
        try load().entries.first { $0.record.source == digest }
    }

    /// Inserts a new app or updates an existing app matching `bundleIdentifier`,
    /// preserving the stable logical `AppRecord.id` and existing `installations`/`dataEvidence`.
    @discardableResult
    public func upsertFromReport(
        _ report: PackageReport,
        preferredMode: ExecutionMode,
        origin: AppOrigin,
        stagedPackageFilename: String?,
        compatibilityNotes: [String],
        at now: Date = Date()
    ) throws -> CatalogEntry {
        var file = try load()
        let host = report.app
        let version = host.version ?? "0.0"

        if let index = file.entries.firstIndex(where: {
            $0.record.bundleIdentifier.lowercased() == host.identifier.lowercased()
        }) {
            var existing = file.entries[index]
            existing.record.name = report.name
            existing.record.bundleIdentifier = host.identifier
            existing.record.version = version
            existing.record.source = report.digest
            existing.record.mode = preferredMode
            existing.origin = origin
            existing.updatedAt = now
            if let stagedPackageFilename {
                existing.stagedPackageFilename = stagedPackageFilename
            }
            existing.compatibilityNotes = compatibilityNotes
            file.entries[index] = existing
            try save(file)
            return existing
        }

        let record = AppRecord(
            name: report.name,
            bundleIdentifier: host.identifier,
            version: version,
            source: report.digest,
            mode: preferredMode,
            installations: []
        )
        let created = CatalogEntry(
            record: record,
            origin: origin,
            importedAt: now,
            updatedAt: now,
            stagedPackageFilename: stagedPackageFilename,
            compatibilityNotes: compatibilityNotes
        )
        file.entries.append(created)
        try save(file)
        return created
    }

    public func recordInstallation(_ installation: Installation, for appID: UUID, at now: Date = Date(),
                                   expectedSource: PackageDigest? = nil) throws {
        var file = try load()
        guard let index = file.entries.firstIndex(where: { $0.record.id == appID }) else {
            throw LibraryError.appNotFound(appID)
        }
        if let expectedSource, file.entries[index].record.source != expectedSource {
            throw LibraryError.packageChangedDuringImport
        }
        var installs = file.entries[index].record.installations
        installs.removeAll { $0.device == installation.device }
        installs.append(installation)
        file.entries[index].record.installations = installs
        file.entries[index].updatedAt = now
        try save(file)
    }

    @discardableResult
    public func remove(id: UUID) throws -> CatalogEntry? {
        var file = try load()
        guard let index = file.entries.firstIndex(where: { $0.record.id == id }) else {
            return nil
        }
        let removed = file.entries.remove(at: index)
        try save(file)
        return removed
    }
}

/// Imports local or freshly downloaded IPA files using `ContainerEngineAPI` (zero duplicate parser),
/// copies verified bytes into an exclusively created private file, verifies exact digest match,
/// and records the resulting entry in `AppCatalogStore`.
public struct LibraryImporter: Sendable {
    public static let capabilities: [EngineCapability] = [
        EngineCapability(.library, "app catalog & repositories", .macOnly, "Imports IPAs, verifies SHA-256 repository downloads, and plans updates."),
        EngineCapability(.library, "live install dispatch", .unavailable, "Stops at .notDispatched until SigningEngine and ConnectEngine install are wired."),
    ]

    public static let maxPackageBytes = 1024 * 1024 * 1024

    private let container: any ContainerEngineAPI
    private let catalog: AppCatalogStore
    private let packagesDirectory: URL

    public init(container: any ContainerEngineAPI, catalog: AppCatalogStore, packagesDirectory: URL) {
        self.container = container
        self.catalog = catalog
        self.packagesDirectory = packagesDirectory
    }

    public func stagedURL(for entry: CatalogEntry) -> URL? {
        guard let filename = entry.stagedPackageFilename,
              !filename.isEmpty,
              !filename.contains("/"),
              filename != ".",
              filename != ".." else {
            return nil
        }
        return packagesDirectory.appendingPathComponent(filename)
    }

    /// Removes any `.ipa` files in `packagesDirectory` that are no longer referenced by `catalog`.
    @discardableResult
    public func cleanupOrphanedPackages() async throws -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: packagesDirectory.path) else { return 0 }
        let entries = try await catalog.entries()
        let referenced = Set(entries.compactMap(\.stagedPackageFilename))
        let contents = try fm.contentsOfDirectory(at: packagesDirectory, includingPropertiesForKeys: nil)
        var removed = 0
        for item in contents where item.pathExtension.lowercased() == "ipa" {
            if !referenced.contains(item.lastPathComponent) {
                try? fm.removeItem(at: item)
                removed += 1
            }
        }
        return removed
    }

    public func importPackage(
        at sourceURL: URL,
        origin: AppOrigin = .localImport,
        preferredMode: ExecutionMode? = nil,
        at now: Date = Date(),
        validateReport: (@Sendable (PackageReport) throws -> Void)? = nil
    ) async throws -> (entry: CatalogEntry, report: PackageReport) {
        // Inspect via shared ContainerEngine (reuses ContinuumPackage readers).
        let report = try container.inspect(sourceURL)
        try validateReport?(report)
        let assessment = container.assess(report)
        let chosenMode: ExecutionMode
        if let preferredMode {
            switch assessment[preferredMode] {
            case .success?:
                chosenMode = preferredMode
            case .failure(let err)?:
                throw LibraryError.unsupportedPackage(err.message)
            case nil:
                throw LibraryError.unsupportedPackage("Requested execution mode is unsupported.")
            }
        } else if case .success? = assessment[.native] {
            chosenMode = .native
        } else if case .success? = assessment[.hosted] {
            chosenMode = .hosted
        } else {
            let reason: String
            if case .failure(let err)? = assessment[.native] {
                reason = err.message
            } else {
                reason = "Package is not compatible with native or hosted execution."
            }
            throw LibraryError.unsupportedPackage(reason)
        }

        // Reuse the existing staged package when the exact same digest is already stored on disk.
        if let existing = try await catalog.entry(bundleIdentifier: report.app.identifier),
           existing.record.source == report.digest,
           let existingURL = stagedURL(for: existing),
           FileManager.default.fileExists(atPath: existingURL.path) {
            let updated = try await catalog.upsertFromReport(
                report,
                preferredMode: chosenMode,
                origin: origin,
                stagedPackageFilename: existing.stagedPackageFilename,
                compatibilityNotes: report.notes,
                at: now
            )
            return (updated, report)
        }

        try FileManager.default.createDirectory(at: packagesDirectory, withIntermediateDirectories: true)
        let filename = "\(UUID().uuidString).ipa"
        let destinationURL = packagesDirectory.appendingPathComponent(filename)

        let stagedDigest = try Self.streamCopyAndHash(from: sourceURL, to: destinationURL, maxBytes: Self.maxPackageBytes)
        guard stagedDigest == report.digest else {
            try? FileManager.default.removeItem(at: destinationURL)
            throw LibraryError.packageChangedDuringImport
        }

        let notes = report.notes
        let entry: CatalogEntry
        do {
            entry = try await catalog.upsertFromReport(
                report,
                preferredMode: chosenMode,
                origin: origin,
                stagedPackageFilename: filename,
                compatibilityNotes: notes,
                at: now
            )
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            throw error
        }
        return (entry, report)
    }

    static func streamCopyAndHash(from sourceURL: URL, to destinationURL: URL, maxBytes: Int) throws -> PackageDigest {
        let inFD = open(sourceURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard inFD >= 0 else { throw LibraryError.packageUnreadable }
        defer { close(inFD) }

        var info = stat()
        guard fstat(inFD, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1 else {
            throw LibraryError.packageUnreadable
        }
        guard info.st_size > 0, info.st_size <= off_t(maxBytes) else {
            throw LibraryError.packageUnreadable
        }

        let outFD = open(destinationURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if outFD < 0 {
            throw (errno == EEXIST) ? LibraryError.fileAlreadyExists : LibraryError.ioFailure
        }
        var succeeded = false
        defer {
            close(outFD)
            if !succeeded { unlink(destinationURL.path) }
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var total = 0
        let expected = Int(info.st_size)

        while total < expected {
            let toRead = min(buffer.count, expected - total)
            let count = buffer.withUnsafeMutableBytes { pread(inFD, $0.baseAddress, toRead, off_t(total)) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw LibraryError.packageUnreadable }
            hasher.update(data: Data(buffer[..<count]))
            var written = 0
            while written < count {
                let n = buffer.withUnsafeBytes { raw in
                    write(outFD, raw.baseAddress!.advanced(by: written), count - written)
                }
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw LibraryError.ioFailure }
                written += n
            }
            total += count
        }

        #if os(Linux)
        guard fsync(outFD) == 0 else { throw LibraryError.ioFailure }
        #else
        guard fcntl(outFD, F_FULLFSYNC) == 0 || fsync(outFD) == 0 else { throw LibraryError.ioFailure }
        #endif
        succeeded = true

        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return PackageDigest(size: total, sha256: hex)
    }
}
