// Release discovery & download transport abstractions for Continuum Next's RenewalEngine.
// Supports stable channel discovery pointers, offline streaming local fixtures, and a
// scoped, credential-free GitHub Releases HTTPS transport.
//
// NOTE: Continuum/Sentinel publisher channels (verified via `UpdateRoot` + `UpdateTrust`)
// are distinct from generic third-party app repositories (owned by `LibraryEngine`).
//
// SECURITY: Never embeds GitHub tokens, cookies, or credentials, never mutates or publishes
// repositories, and treats all feed entries/URLs as untrusted pointers until verified.

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum ReleaseTransportError: Error, Equatable, Sendable {
    case invalidResource
    case disallowedHost(String)
    case insecureScheme
    case httpStatus(Int)
    case responseTooLarge
    case sizeMismatch
    case fileAlreadyExists
    case ioFailure
}

/// A resource pointer supplied by an explicit feed configuration.
public enum ReleaseResourceRef: Equatable, Codable, Sendable {
    case localFile(URL)
    case remoteHTTPS(URL)
}

/// Stable channel discovery pointer (JSON) resolving the latest signed release for one app/channel.
/// Untrusted until referenced key list, manifest, and artifact pass cryptographic verification.
public struct ChannelFeedPointer: Equatable, Codable, Sendable {
    public static let maxBytes = 16 * 1024

    public let schema: Int
    public let appIdentifier: String
    public let channel: String
    public let keyListRef: ReleaseResourceRef
    public let manifestRef: ReleaseResourceRef
    public let artifactRef: ReleaseResourceRef

    public init(
        schema: Int = 1,
        appIdentifier: String,
        channel: String,
        keyListRef: ReleaseResourceRef,
        manifestRef: ReleaseResourceRef,
        artifactRef: ReleaseResourceRef
    ) {
        self.schema = schema
        self.appIdentifier = appIdentifier
        self.channel = channel
        self.keyListRef = keyListRef
        self.manifestRef = manifestRef
        self.artifactRef = artifactRef
    }

    public func toFeedConfig(expectedAppIdentifier: String, expectedChannel: String) throws -> ReleaseFeedConfig {
        guard schema == 1,
              appIdentifier.lowercased() == expectedAppIdentifier.lowercased(),
              channel == expectedChannel else {
            throw ReleaseTransportError.invalidResource
        }
        return ReleaseFeedConfig(
            appIdentifier: appIdentifier,
            channel: channel,
            keyListRef: keyListRef,
            manifestRef: manifestRef,
            artifactRef: artifactRef
        )
    }
}

/// Untrusted discovery pointers for one app's publisher update channel.
public struct ReleaseFeedConfig: Equatable, Codable, Sendable {
    public let appIdentifier: String
    public let channel: String
    public let keyListRef: ReleaseResourceRef
    public let manifestRef: ReleaseResourceRef
    public let artifactRef: ReleaseResourceRef

    public init(
        appIdentifier: String,
        channel: String,
        keyListRef: ReleaseResourceRef,
        manifestRef: ReleaseResourceRef,
        artifactRef: ReleaseResourceRef
    ) {
        self.appIdentifier = appIdentifier
        self.channel = channel
        self.keyListRef = keyListRef
        self.manifestRef = manifestRef
        self.artifactRef = artifactRef
    }
}

public protocol ReleaseTransport: Sendable {
    func fetchMetadata(_ source: ReleaseResourceRef, maxBytes: Int) async throws -> Data
    func downloadArtifact(
        _ source: ReleaseResourceRef,
        to destination: URL,
        expectedSize: Int,
        onProgress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws
}

public extension ReleaseTransport {
    func downloadArtifact(_ source: ReleaseResourceRef, to destination: URL, expectedSize: Int) async throws {
        try await downloadArtifact(source, to: destination, expectedSize: expectedSize, onProgress: nil)
    }
}

/// Helper for exclusively creating a new private file (`O_CREAT | O_EXCL | O_NOFOLLOW`, `0o600`).
enum ExclusiveFileWriter {
    static func createPrivateFile(at url: URL) throws -> Int32 {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd < 0 {
            if errno == EEXIST { throw ReleaseTransportError.fileAlreadyExists }
            throw ReleaseTransportError.ioFailure
        }
        return fd
    }

    static func writeAll(fd: Int32, bytes: UnsafeRawBufferPointer) throws {
        var offset = 0
        guard let base = bytes.baseAddress else { return }
        while offset < bytes.count {
            let written = write(fd, base.advanced(by: offset), bytes.count - offset)
            if written < 0, errno == EINTR { continue }
            guard written > 0 else { throw ReleaseTransportError.ioFailure }
            offset += written
        }
    }

    static func sync(fd: Int32) throws {
        #if os(Linux)
        guard fsync(fd) == 0 else { throw ReleaseTransportError.ioFailure }
        #else
        guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw ReleaseTransportError.ioFailure }
        #endif
    }
}

// MARK: - Offline Streaming Local Fixture Transport

/// Fixture-only offline transport reading bounded regular local files (`O_NOFOLLOW`) and
/// streaming artifact copies in 64 KiB chunks into an exclusively created private file.
public struct LocalFixtureTransport: ReleaseTransport {
    public init() {}

    public func fetchMetadata(_ source: ReleaseResourceRef, maxBytes: Int) async throws -> Data {
        guard case .localFile(let url) = source else {
            throw ReleaseTransportError.invalidResource
        }
        return try UpdateArtifactVerifier.readBoundedRegularFile(at: url, maxBytes: maxBytes)
    }

    public func downloadArtifact(
        _ source: ReleaseResourceRef,
        to destination: URL,
        expectedSize: Int,
        onProgress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws {
        guard case .localFile(let url) = source else {
            throw ReleaseTransportError.invalidResource
        }
        guard expectedSize > 0, expectedSize <= UpdateTrust.maxArtifactBytes else {
            throw ReleaseTransportError.sizeMismatch
        }

        let inFD = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard inFD >= 0 else { throw ReleaseTransportError.ioFailure }
        defer { close(inFD) }

        var info = stat()
        guard fstat(inFD, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1 else {
            throw ReleaseTransportError.invalidResource
        }
        guard info.st_size == off_t(expectedSize) else {
            throw ReleaseTransportError.sizeMismatch
        }

        let outFD = try ExclusiveFileWriter.createPrivateFile(at: destination)
        var succeeded = false
        defer {
            close(outFD)
            if !succeeded { unlink(destination.path) }
        }

        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var total: Int64 = 0
        while total < Int64(expectedSize) {
            try Task.checkCancellation()
            let toRead = min(buffer.count, expectedSize - Int(total))
            let readCount = buffer.withUnsafeMutableBytes { ptr in
                pread(inFD, ptr.baseAddress, toRead, off_t(total))
            }
            if readCount < 0, errno == EINTR { continue }
            guard readCount > 0 else { throw ReleaseTransportError.sizeMismatch }
            try buffer.withUnsafeBytes { raw in
                let slice = UnsafeRawBufferPointer(start: raw.baseAddress, count: readCount)
                try ExclusiveFileWriter.writeAll(fd: outFD, bytes: slice)
            }
            total += Int64(readCount)
            onProgress?(total, Int64(expectedSize))
        }
        try ExclusiveFileWriter.sync(fd: outFD)
        succeeded = true
    }
}

// MARK: - Scoped Credential-Free GitHub Releases Transport

/// Read-only HTTPS transport for GitHub Releases and release assets.
/// Uses an ephemeral `URLSession` with no cookies, cache, or credentials, and rejects
/// non-HTTPS URLs, non-allowlisted hosts, and redirects outside the allowlist.
public final class GitHubReleaseTransport: NSObject, ReleaseTransport, URLSessionTaskDelegate, @unchecked Sendable {
    public static let defaultAllowedHosts: Set<String> = [
        "api.github.com",
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]

    public let allowedHosts: Set<String>
    private let session: URLSession

    public init(allowedHosts: Set<String> = GitHubReleaseTransport.defaultAllowedHosts, timeout: TimeInterval = 30) {
        self.allowedHosts = Set(allowedHosts.map { $0.lowercased() })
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

    /// Validates that a URL uses `https` and targets an allowlisted host without embedded credentials.
    public static func validateURL(_ url: URL, allowedHosts: Set<String> = defaultAllowedHosts) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ReleaseTransportError.invalidResource
        }
        guard components.scheme?.lowercased() == "https" else {
            throw ReleaseTransportError.insecureScheme
        }
        guard components.user == nil, components.password == nil else {
            throw ReleaseTransportError.invalidResource
        }
        guard let host = components.host?.lowercased(), !host.isEmpty else {
            throw ReleaseTransportError.invalidResource
        }
        let normalizedAllowed = Set(allowedHosts.map { $0.lowercased() })
        guard normalizedAllowed.contains(host) else {
            throw ReleaseTransportError.disallowedHost(host)
        }
    }

    /// Pure redirect policy helper (directly unit-testable offline).
    /// Returns a sanitized request with `Authorization`/`Cookie` stripped, or `nil` if disallowed.
    public static func sanitizeRedirect(
        _ request: URLRequest,
        allowedHosts: Set<String> = defaultAllowedHosts
    ) -> URLRequest? {
        guard let url = request.url else { return nil }
        guard (try? validateURL(url, allowedHosts: allowedHosts)) != nil else { return nil }
        var sanitized = request
        sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
        return sanitized
    }

    /// Builds a read-only GitHub Releases asset URL for a public `owner/repo` release tag and filename.
    public static func releaseAssetURL(owner: String, repository: String, tag: String, assetName: String) throws -> URL {
        func isSafeSegment(_ text: String) -> Bool {
            !text.isEmpty && text != "." && text != ".."
                && text.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                        || $0 == 45 || $0 == 46 || $0 == 95
                }
        }
        guard isSafeSegment(owner), isSafeSegment(repository), isSafeSegment(tag), isSafeSegment(assetName) else {
            throw ReleaseTransportError.invalidResource
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "github.com"
        components.path = "/\(owner)/\(repository)/releases/download/\(tag)/\(assetName)"
        guard let url = components.url else { throw ReleaseTransportError.invalidResource }
        try validateURL(url)
        return url
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(Self.sanitizeRedirect(request, allowedHosts: allowedHosts))
    }

    public func fetchMetadata(_ source: ReleaseResourceRef, maxBytes: Int) async throws -> Data {
        guard case .remoteHTTPS(let url) = source else {
            throw ReleaseTransportError.invalidResource
        }
        guard maxBytes > 0 else { throw ReleaseTransportError.responseTooLarge }
        try Self.validateURL(url, allowedHosts: allowedHosts)

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        request.setValue(nil, forHTTPHeaderField: "Cookie")

        let (bytes, response) = try await session.bytes(for: request, delegate: self)
        guard let http = response as? HTTPURLResponse else {
            throw ReleaseTransportError.invalidResource
        }
        if let finalURL = http.url {
            try Self.validateURL(finalURL, allowedHosts: allowedHosts)
        }
        guard http.statusCode == 200 else {
            throw ReleaseTransportError.httpStatus(http.statusCode)
        }
        if http.expectedContentLength > Int64(maxBytes) {
            throw ReleaseTransportError.responseTooLarge
        }

        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            if data.count >= maxBytes {
                throw ReleaseTransportError.responseTooLarge
            }
            data.append(byte)
        }
        return data
    }

    public func downloadArtifact(
        _ source: ReleaseResourceRef,
        to destination: URL,
        expectedSize: Int,
        onProgress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws {
        guard case .remoteHTTPS(let url) = source else {
            throw ReleaseTransportError.invalidResource
        }
        guard expectedSize > 0, expectedSize <= UpdateTrust.maxArtifactBytes else {
            throw ReleaseTransportError.sizeMismatch
        }
        try Self.validateURL(url, allowedHosts: allowedHosts)

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        request.setValue(nil, forHTTPHeaderField: "Cookie")

        let (bytes, response) = try await session.bytes(for: request, delegate: self)
        guard let http = response as? HTTPURLResponse else {
            throw ReleaseTransportError.invalidResource
        }
        if let finalURL = http.url {
            try Self.validateURL(finalURL, allowedHosts: allowedHosts)
        }
        guard http.statusCode == 200 else {
            throw ReleaseTransportError.httpStatus(http.statusCode)
        }
        if http.expectedContentLength > 0, http.expectedContentLength != Int64(expectedSize) {
            throw ReleaseTransportError.sizeMismatch
        }

        // Create exclusively with O_CREAT | O_EXCL | O_NOFOLLOW (0o600); never overwrite existing files.
        let outFD = try ExclusiveFileWriter.createPrivateFile(at: destination)
        var succeeded = false
        defer {
            close(outFD)
            if !succeeded { unlink(destination.path) }
        }

        var total: Int64 = 0
        var chunk = Data()
        chunk.reserveCapacity(64 * 1024)
        for try await byte in bytes {
            try Task.checkCancellation()
            total += 1
            if total > Int64(expectedSize) {
                throw ReleaseTransportError.sizeMismatch
            }
            chunk.append(byte)
            if chunk.count >= 64 * 1024 {
                try chunk.withUnsafeBytes { raw in
                    try ExclusiveFileWriter.writeAll(fd: outFD, bytes: raw)
                }
                chunk.removeAll(keepingCapacity: true)
                onProgress?(total, Int64(expectedSize))
            }
        }
        if !chunk.isEmpty {
            try chunk.withUnsafeBytes { raw in
                try ExclusiveFileWriter.writeAll(fd: outFD, bytes: raw)
            }
            onProgress?(total, Int64(expectedSize))
        }
        guard total == Int64(expectedSize) else {
            throw ReleaseTransportError.sizeMismatch
        }
        try ExclusiveFileWriter.sync(fd: outFD)
        succeeded = true
    }
}

/// Resolves GitHub Releases API JSON (`/repos/{owner}/{repo}/releases/latest`) into
/// validated `ReleaseResourceRef` / `ChannelFeedPointer` entries without ever requiring
/// the user to visit GitHub manually.
public enum GitHubReleasesIndex {
    public struct ResolvedRelease: Equatable, Sendable {
        public let tagName: String
        public let pointerRef: ReleaseResourceRef?
        public let feedPointer: ChannelFeedPointer?
    }

    public static func latestReleaseAPIURL(owner: String, repository: String) throws -> URL {
        guard isSafeSegment(owner), isSafeSegment(repository) else {
            throw ReleaseTransportError.invalidResource
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        components.path = "/repos/\(owner)/\(repository)/releases/latest"
        guard let url = components.url else { throw ReleaseTransportError.invalidResource }
        return url
    }

    public static func parseRelease(
        data: Data,
        appIdentifier: String,
        channel: String,
        pointerAssetName: String = "channel-feed.json",
        keyListAssetName: String = "keys.json",
        manifestAssetName: String = "manifest.json",
        artifactAssetName: String? = nil,
        allowedHosts: Set<String> = GitHubReleaseTransport.defaultAllowedHosts
    ) throws -> ResolvedRelease {
        guard data.count <= UpdateTrust.maxBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = (root["tag_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !tag.isEmpty,
              let assets = root["assets"] as? [[String: Any]] else {
            throw ReleaseTransportError.invalidResource
        }

        var urlsByName: [String: URL] = [:]
        for asset in assets {
            guard let name = (asset["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty,
                  let rawURL = asset["browser_download_url"] as? String,
                  let url = URL(string: rawURL) else {
                continue
            }
            try GitHubReleaseTransport.validateURL(url, allowedHosts: allowedHosts)
            guard urlsByName[name] == nil else { throw ReleaseTransportError.invalidResource }
            urlsByName[name] = url
        }

        let pointerRef = urlsByName[pointerAssetName].map { ReleaseResourceRef.remoteHTTPS($0) }
        let candidateNames = urlsByName.keys.filter { $0.hasSuffix(".ipa") }
        let selectedArtifact = artifactAssetName ?? (candidateNames.count == 1 ? candidateNames.first : nil)
        let feedPointer: ChannelFeedPointer?
        if let keysURL = urlsByName[keyListAssetName],
           let manifestURL = urlsByName[manifestAssetName],
           let ipaName = selectedArtifact,
           let artifactURL = urlsByName[ipaName] {
            feedPointer = ChannelFeedPointer(
                appIdentifier: appIdentifier,
                channel: channel,
                keyListRef: .remoteHTTPS(keysURL),
                manifestRef: .remoteHTTPS(manifestURL),
                artifactRef: .remoteHTTPS(artifactURL)
            )
        } else {
            feedPointer = nil
        }

        guard pointerRef != nil || feedPointer != nil else {
            throw ReleaseTransportError.invalidResource
        }
        return ResolvedRelease(tagName: tag, pointerRef: pointerRef, feedPointer: feedPointer)
    }

    private static func isSafeSegment(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 100 && value != "." && !value.contains("..") &&
            value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
                (97...122).contains($0) || $0 == 45 || $0 == 95 || $0 == 46 }
    }
}
