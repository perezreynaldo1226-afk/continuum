// Continuum Next — LibraryEngine Slice 2: Controlled repository/source parser
// and bounded streaming download manager.
//
// NOTE: Third-party app repositories are UNTRUSTED discovery feeds (compatible with
// standard AltStore/SideStore JSON repository format). They do NOT replace Continuum's
// root-signed release verification (`RenewalEngine`). Every downloaded package must still
// pass `LibraryImporter` -> `ContainerEngine.inspect` -> `SigningEngine` -> `ConnectEngine`.

import ContinuumCore
import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum RepositoryError: Error, Equatable, Sendable {
    case feedTooLarge
    case malformedFeed
    case insecureURL
    case invalidURL
    case downloadFailed
    case sizeMismatch
    case hashMismatch
    case fileAlreadyExists
    case ioFailure
}

public struct RepositoryAppVersion: Codable, Equatable, Sendable {
    public let version: String
    public let date: String?
    public let localizedDescription: String?
    public let downloadURL: URL
    public let size: Int?
    public let sha256: String?
    public let minOSVersion: String?

    public init(
        version: String,
        date: String? = nil,
        localizedDescription: String? = nil,
        downloadURL: URL,
        size: Int? = nil,
        sha256: String? = nil,
        minOSVersion: String? = nil
    ) {
        self.version = version
        self.date = date
        self.localizedDescription = localizedDescription
        self.downloadURL = downloadURL
        self.size = size
        self.sha256 = sha256
        self.minOSVersion = minOSVersion
    }
}

public struct RepositoryApp: Codable, Equatable, Identifiable, Sendable {
    public var id: String { bundleIdentifier }
    public let name: String
    public let bundleIdentifier: String
    public let developerName: String?
    public let localizedDescription: String?
    public let iconURL: URL?
    public let versions: [RepositoryAppVersion]

    public var latestVersion: RepositoryAppVersion? { versions.first }

    public init(
        name: String,
        bundleIdentifier: String,
        developerName: String? = nil,
        localizedDescription: String? = nil,
        iconURL: URL? = nil,
        versions: [RepositoryAppVersion]
    ) {
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.developerName = developerName
        self.localizedDescription = localizedDescription
        self.iconURL = iconURL
        self.versions = versions
    }
}

public struct RepositoryCatalog: Codable, Equatable, Sendable {
    public static let maxFeedBytes = 2 * 1024 * 1024
    public static let maxApps = 2000
    public static let maxVersionsPerApp = 200

    public let name: String
    public let identifier: String?
    public let sourceURL: URL?
    public let apps: [RepositoryApp]

    public init(name: String, identifier: String? = nil, sourceURL: URL? = nil, apps: [RepositoryApp]) {
        self.name = name
        self.identifier = identifier
        self.sourceURL = sourceURL
        self.apps = apps
    }

    /// Parses an AltStore/SideStore-compatible JSON repository feed with strict size,
    /// deduplication, and HTTPS URL checks.
    public static func parse(data: Data, sourceURL: URL? = nil, allowLocalFixtureURLs: Bool = false) throws -> RepositoryCatalog {
        guard data.count <= maxFeedBytes else { throw RepositoryError.feedTooLarge }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawName = (root["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawName.isEmpty,
              let rawApps = root["apps"] as? [[String: Any]] else {
            throw RepositoryError.malformedFeed
        }

        let repoID = (root["identifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var seenBundleIDs = Set<String>()
        var parsedApps: [RepositoryApp] = []
        parsedApps.reserveCapacity(min(rawApps.count, maxApps))

        for raw in rawApps.prefix(maxApps) {
            guard let appName = (raw["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !appName.isEmpty,
                  let bundleID = (raw["bundleIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !bundleID.isEmpty else {
                continue
            }
            let lowerID = bundleID.lowercased()
            guard seenBundleIDs.insert(lowerID).inserted else { continue }

            var versions: [RepositoryAppVersion] = []
            if let rawVersions = raw["versions"] as? [[String: Any]] {
                for v in rawVersions.prefix(maxVersionsPerApp) {
                    if let parsed = parseVersion(v, allowLocalFixtureURLs: allowLocalFixtureURLs) {
                        versions.append(parsed)
                    }
                }
            } else if let direct = parseVersion(raw, allowLocalFixtureURLs: allowLocalFixtureURLs) {
                versions.append(direct)
            }

            // Sort newest-first using numeric-aware comparison.
            versions.sort { compareVersions($0.version, $1.version) == .orderedDescending }

            let dev = (raw["developerName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let desc = (raw["localizedDescription"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let iconURL = (raw["iconURL"] as? String).flatMap { try? validatedURL($0, allowLocal: allowLocalFixtureURLs) }

            if !versions.isEmpty {
                parsedApps.append(RepositoryApp(
                    name: appName,
                    bundleIdentifier: bundleID,
                    developerName: dev,
                    localizedDescription: desc,
                    iconURL: iconURL,
                    versions: versions
                ))
            }
        }

        return RepositoryCatalog(name: rawName, identifier: repoID, sourceURL: sourceURL, apps: parsedApps)
    }

    /// Returns the newest version strictly newer than `entry.record.version`, if any.
    public func availableUpdate(for entry: CatalogEntry) -> RepositoryAppVersion? {
        let lower = entry.record.bundleIdentifier.lowercased()
        guard let app = apps.first(where: { $0.bundleIdentifier.lowercased() == lower }),
              let latest = app.latestVersion else {
            return nil
        }
        return Self.compareVersions(latest.version, entry.record.version) == .orderedDescending ? latest : nil
    }

    public static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        lhs.compare(rhs, options: [.numeric, .caseInsensitive])
    }

    public static func validatedURL(_ raw: String, allowLocal: Bool = false) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased() else {
            throw RepositoryError.invalidURL
        }
        guard components.user == nil, components.password == nil else {
            throw RepositoryError.insecureURL
        }
        if scheme == "https" {
            guard let host = components.host, !host.isEmpty else { throw RepositoryError.invalidURL }
            return url
        }
        if allowLocal && scheme == "file" {
            return url
        }
        throw RepositoryError.insecureURL
    }

    private static func parseVersion(_ dict: [String: Any], allowLocalFixtureURLs: Bool) -> RepositoryAppVersion? {
        guard let version = (dict["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !version.isEmpty,
              let urlString = dict["downloadURL"] as? String,
              let downloadURL = try? validatedURL(urlString, allowLocal: allowLocalFixtureURLs) else {
            return nil
        }
        let size: Int?
        if let n = dict["size"] as? Int, n > 0 {
            size = n
        } else if let n = dict["size"] as? NSNumber, n.intValue > 0 {
            size = n.intValue
        } else {
            size = nil
        }
        let sha256: String?
        if let rawSHA = (dict["sha256"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           rawSHA.utf8.count == 64,
           rawSHA.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
            sha256 = rawSHA
        } else {
            sha256 = nil
        }
        return RepositoryAppVersion(
            version: version,
            date: dict["date"] as? String,
            localizedDescription: dict["localizedDescription"] as? String,
            downloadURL: downloadURL,
            size: size,
            sha256: sha256,
            minOSVersion: dict["minOSVersion"] as? String
        )
    }
}

// MARK: - Download Manager

public protocol LibraryDownloadTransport: Sendable {
    func download(
        from url: URL,
        to destination: URL,
        maxBytes: Int,
        expectedSize: Int?,
        onProgress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> PackageDigest
}

/// Offline streaming fixture transport (64 KiB chunks, `O_NOFOLLOW`, `O_CREAT | O_EXCL`, `0o600`).
public struct FixtureLibraryDownloadTransport: LibraryDownloadTransport {
    public init() {}

    public func download(
        from url: URL,
        to destination: URL,
        maxBytes: Int,
        expectedSize: Int?,
        onProgress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> PackageDigest {
        guard url.isFileURL else { throw RepositoryError.insecureURL }
        let inFD = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard inFD >= 0 else { throw RepositoryError.downloadFailed }
        defer { close(inFD) }

        var info = stat()
        guard fstat(inFD, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1 else {
            throw RepositoryError.downloadFailed
        }
        let fileSize = Int(info.st_size)
        guard fileSize > 0, fileSize <= maxBytes else { throw RepositoryError.sizeMismatch }
        if let expectedSize, fileSize != expectedSize { throw RepositoryError.sizeMismatch }

        let outFD = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if outFD < 0 {
            throw (errno == EEXIST) ? RepositoryError.fileAlreadyExists : RepositoryError.ioFailure
        }
        var succeeded = false
        defer {
            close(outFD)
            if !succeeded { unlink(destination.path) }
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var total = 0
        while total < fileSize {
            try Task.checkCancellation()
            let toRead = min(buffer.count, fileSize - total)
            let count = buffer.withUnsafeMutableBytes { pread(inFD, $0.baseAddress, toRead, off_t(total)) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw RepositoryError.downloadFailed }
            hasher.update(data: Data(buffer[..<count]))
            var written = 0
            while written < count {
                let n = buffer.withUnsafeBytes { write(outFD, $0.baseAddress!.advanced(by: written), count - written) }
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw RepositoryError.ioFailure }
                written += n
            }
            total += count
            onProgress?(Int64(total), Int64(fileSize))
        }

        #if os(Linux)
        guard fsync(outFD) == 0 else { throw RepositoryError.ioFailure }
        #else
        guard fcntl(outFD, F_FULLFSYNC) == 0 || fsync(outFD) == 0 else { throw RepositoryError.ioFailure }
        #endif
        succeeded = true

        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return PackageDigest(size: total, sha256: hex)
    }
}

/// Credential-free HTTPS-only download transport for third-party repository packages.
public final class HTTPSLibraryDownloadTransport: NSObject, LibraryDownloadTransport, URLSessionTaskDelegate, @unchecked Sendable {
    private let session: URLSession

    public init(timeout: TimeInterval = 30) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout * 4, 120)
        self.session = URLSession(configuration: config)
        super.init()
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              (try? RepositoryCatalog.validatedURL(url.absoluteString, allowLocal: false)) != nil else {
            completionHandler(nil)
            return
        }
        var sanitized = request
        sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
        completionHandler(sanitized)
    }

    public func download(
        from url: URL,
        to destination: URL,
        maxBytes: Int,
        expectedSize: Int?,
        onProgress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> PackageDigest {
        _ = try RepositoryCatalog.validatedURL(url.absoluteString, allowLocal: false)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        request.setValue(nil, forHTTPHeaderField: "Cookie")

        let (bytes, response) = try await session.bytes(for: request, delegate: self)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw RepositoryError.downloadFailed
        }
        if let finalURL = http.url {
            _ = try RepositoryCatalog.validatedURL(finalURL.absoluteString, allowLocal: false)
        }
        if http.expectedContentLength > Int64(maxBytes) {
            throw RepositoryError.sizeMismatch
        }
        if let expectedSize, http.expectedContentLength > 0, http.expectedContentLength != Int64(expectedSize) {
            throw RepositoryError.sizeMismatch
        }

        let outFD = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if outFD < 0 {
            throw (errno == EEXIST) ? RepositoryError.fileAlreadyExists : RepositoryError.ioFailure
        }
        var succeeded = false
        defer {
            close(outFD)
            if !succeeded { unlink(destination.path) }
        }

        let reportedTotal: Int64? = expectedSize.map { Int64($0) } ?? (http.expectedContentLength > 0 ? http.expectedContentLength : nil)
        var hasher = SHA256()
        var chunk = Data()
        chunk.reserveCapacity(64 * 1024)
        var total = 0

        for try await byte in bytes {
            try Task.checkCancellation()
            total += 1
            if total > maxBytes { throw RepositoryError.sizeMismatch }
            if let expectedSize, total > expectedSize { throw RepositoryError.sizeMismatch }
            chunk.append(byte)
            if chunk.count >= 64 * 1024 {
                hasher.update(data: chunk)
                try chunk.withUnsafeBytes { raw in
                    var written = 0
                    while written < raw.count {
                        let n = write(outFD, raw.baseAddress!.advanced(by: written), raw.count - written)
                        if n < 0, errno == EINTR { continue }
                        guard n > 0 else { throw RepositoryError.ioFailure }
                        written += n
                    }
                }
                chunk.removeAll(keepingCapacity: true)
                onProgress?(Int64(total), reportedTotal)
            }
        }
        if !chunk.isEmpty {
            hasher.update(data: chunk)
            try chunk.withUnsafeBytes { raw in
                var written = 0
                while written < raw.count {
                    let n = write(outFD, raw.baseAddress!.advanced(by: written), raw.count - written)
                    if n < 0, errno == EINTR { continue }
                    guard n > 0 else { throw RepositoryError.ioFailure }
                    written += n
                }
            }
            onProgress?(Int64(total), reportedTotal)
        }
        guard total > 0 else { throw RepositoryError.sizeMismatch }
        if let expectedSize, total != expectedSize { throw RepositoryError.sizeMismatch }

        #if os(Linux)
        guard fsync(outFD) == 0 else { throw RepositoryError.ioFailure }
        #else
        guard fcntl(outFD, F_FULLFSYNC) == 0 || fsync(outFD) == 0 else { throw RepositoryError.ioFailure }
        #endif
        succeeded = true

        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return PackageDigest(size: total, sha256: hex)
    }
}

/// Downloads a repository app version into exclusive private staging, checks size & optional
/// SHA-256, then imports it through `LibraryImporter` (reusing `ContainerEngineAPI`).
public actor LibraryDownloadManager {
    private let transport: any LibraryDownloadTransport
    private let stagingDirectory: URL
    private let importer: LibraryImporter

    public init(
        transport: any LibraryDownloadTransport,
        stagingDirectory: URL,
        importer: LibraryImporter
    ) {
        self.transport = transport
        self.stagingDirectory = stagingDirectory
        self.importer = importer
    }

    public func downloadAndImport(
        version: RepositoryAppVersion,
        origin: AppOrigin,
        maxBytes: Int = LibraryImporter.maxPackageBytes,
        at now: Date = Date(),
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> (entry: CatalogEntry, report: PackageReport) {
        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let stagedURL = stagingDirectory.appendingPathComponent("\(UUID().uuidString).download.ipa")
        defer { try? FileManager.default.removeItem(at: stagedURL) }

        let digest = try await transport.download(
            from: version.downloadURL,
            to: stagedURL,
            maxBytes: maxBytes,
            expectedSize: version.size,
            onProgress: onProgress
        )
        if let expectedSHA = version.sha256, digest.sha256 != expectedSHA.lowercased() {
            throw RepositoryError.hashMismatch
        }
        return try await importer.importPackage(at: stagedURL, origin: origin, at: now)
    }

    /// Fetches and parses a repository feed JSON from a validated URL (bounded to `RepositoryCatalog.maxFeedBytes`).
    public func fetchRepository(
        from url: URL,
        allowLocalFixtureURLs: Bool = false
    ) async throws -> RepositoryCatalog {
        let validatedURL = try RepositoryCatalog.validatedURL(url.absoluteString, allowLocal: allowLocalFixtureURLs)
        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let stagedFeedURL = stagingDirectory.appendingPathComponent("\(UUID().uuidString).feed.json")
        defer { try? FileManager.default.removeItem(at: stagedFeedURL) }

        _ = try await transport.download(
            from: validatedURL,
            to: stagedFeedURL,
            maxBytes: RepositoryCatalog.maxFeedBytes,
            expectedSize: nil,
            onProgress: nil
        )
        let data = try Data(contentsOf: stagedFeedURL)
        return try RepositoryCatalog.parse(
            data: data,
            sourceURL: validatedURL,
            allowLocalFixtureURLs: allowLocalFixtureURLs
        )
    }
}

/// Durable file-backed store for user-subscribed third-party repositories.
/// Fails closed on corrupt/unreadable files so existing subscriptions are never silently wiped.
public actor RepositoryStore {
    private struct StoreFile: Codable {
        var schema = ContractVersion.current
        var repositories: [RepositoryCatalog] = []
    }

    public static let maxBytes = 4 * 1024 * 1024
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    private func load() throws -> StoreFile {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return StoreFile() }
        let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw RepositoryError.ioFailure }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1 else {
            throw RepositoryError.ioFailure
        }
        guard info.st_size >= 0, info.st_size <= off_t(Self.maxBytes) else {
            throw RepositoryError.feedTooLarge
        }

        let expected = Int(info.st_size)
        var data = Data()
        data.reserveCapacity(expected)
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count < expected {
            let toRead = min(buffer.count, expected - data.count)
            let count = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, toRead, off_t(data.count)) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw RepositoryError.ioFailure }
            data.append(contentsOf: buffer[..<count])
        }

        guard let decoded = try? JSONDecoder().decode(StoreFile.self, from: data),
              decoded.schema == ContractVersion.current else {
            throw RepositoryError.malformedFeed
        }
        return decoded
    }

    private func save(_ file: StoreFile) throws {
        let data = try JSONEncoder().encode(file)
        guard data.count <= Self.maxBytes else { throw RepositoryError.feedTooLarge }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: fileURL, options: .atomic)
        #endif
    }

    public func all() throws -> [RepositoryCatalog] {
        try load().repositories
    }

    @discardableResult
    public func upsert(_ catalog: RepositoryCatalog) throws -> [RepositoryCatalog] {
        if let sourceURL = catalog.sourceURL, !sourceURL.isFileURL {
            _ = try RepositoryCatalog.validatedURL(sourceURL.absoluteString, allowLocal: false)
        }
        var file = try load()
        if let idx = file.repositories.firstIndex(where: {
            ($0.sourceURL != nil && $0.sourceURL == catalog.sourceURL)
                || ($0.identifier != nil && $0.identifier == catalog.identifier)
                || $0.name.caseInsensitiveCompare(catalog.name) == .orderedSame
        }) {
            file.repositories[idx] = catalog
        } else {
            file.repositories.append(catalog)
        }
        try save(file)
        return file.repositories
    }

    @discardableResult
    public func remove(named name: String) throws -> [RepositoryCatalog] {
        var file = try load()
        file.repositories.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        try save(file)
        return file.repositories
    }
}
