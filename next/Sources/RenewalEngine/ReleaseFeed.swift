// Release discovery & download transport abstractions for Continuum Next's RenewalEngine.
// Supports offline local fixture channels and a scoped, credential-free GitHub Releases
// HTTPS transport (strict host allowlist, redirect validation, bounded streaming reads).
//
// SECURITY: Never embeds GitHub tokens, cookies, or credentials, never mutates or publishes
// repositories, and treats all feed entries/URLs as untrusted pointers until verified by
// `UpdateRoot`, `UpdateTrust`, and `UpdateArtifactVerifier`.

import Foundation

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

/// Untrusted discovery pointers for one app's update channel.
/// Every referenced file MUST still pass `UpdateRoot`, `UpdateTrust`, and `UpdateArtifactVerifier`.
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
    func downloadArtifact(_ source: ReleaseResourceRef, to destination: URL, expectedSize: Int) async throws
}

// MARK: - Offline Local Fixture Transport

/// Purely offline transport reading bounded regular local files (`O_NOFOLLOW`) and copying
/// fixture artifacts atomically without overwriting existing files.
public struct LocalFixtureTransport: ReleaseTransport {
    public init() {}

    public func fetchMetadata(_ source: ReleaseResourceRef, maxBytes: Int) async throws -> Data {
        guard case .localFile(let url) = source else {
            throw ReleaseTransportError.invalidResource
        }
        return try UpdateArtifactVerifier.readBoundedRegularFile(at: url, maxBytes: maxBytes)
    }

    public func downloadArtifact(_ source: ReleaseResourceRef, to destination: URL, expectedSize: Int) async throws {
        guard case .localFile(let url) = source else {
            throw ReleaseTransportError.invalidResource
        }
        guard expectedSize > 0, expectedSize <= UpdateTrust.maxArtifactBytes else {
            throw ReleaseTransportError.sizeMismatch
        }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw ReleaseTransportError.fileAlreadyExists
        }
        let bytes = try UpdateArtifactVerifier.readBoundedRegularFile(at: url, maxBytes: expectedSize)
        guard bytes.count == expectedSize else {
            throw ReleaseTransportError.sizeMismatch
        }
        do {
            try bytes.write(to: destination, options: [.atomic])
        } catch {
            throw ReleaseTransportError.ioFailure
        }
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
        // Super init before creating URLSession referencing self as delegate.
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

    /// Builds a read-only GitHub Releases asset URL for a public `owner/repo` release tag and filename.
    /// Never embeds credentials or tokens.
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
        guard let url = request.url else {
            completionHandler(nil)
            return
        }
        do {
            try Self.validateURL(url, allowedHosts: allowedHosts)
            // Strip any accidental sensitive headers across redirects.
            var sanitized = request
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
            completionHandler(sanitized)
        } catch {
            completionHandler(nil)
        }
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
            if data.count >= maxBytes {
                throw ReleaseTransportError.responseTooLarge
            }
            data.append(byte)
        }
        return data
    }

    public func downloadArtifact(_ source: ReleaseResourceRef, to destination: URL, expectedSize: Int) async throws {
        guard case .remoteHTTPS(let url) = source else {
            throw ReleaseTransportError.invalidResource
        }
        guard expectedSize > 0, expectedSize <= UpdateTrust.maxArtifactBytes else {
            throw ReleaseTransportError.sizeMismatch
        }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw ReleaseTransportError.fileAlreadyExists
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

        let tempURL = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).download")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        guard let handle = try? FileHandle(forWritingTo: tempURL) else {
            throw ReleaseTransportError.ioFailure
        }
        var total = 0
        var chunk = Data()
        chunk.reserveCapacity(64 * 1024)
        do {
            for try await byte in bytes {
                total += 1
                if total > expectedSize {
                    try? handle.close()
                    throw ReleaseTransportError.sizeMismatch
                }
                chunk.append(byte)
                if chunk.count >= 64 * 1024 {
                    try handle.write(contentsOf: chunk)
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            if !chunk.isEmpty {
                try handle.write(contentsOf: chunk)
            }
            try handle.synchronize()
            try handle.close()
        } catch let err as ReleaseTransportError {
            try? handle.close()
            throw err
        } catch {
            try? handle.close()
            throw ReleaseTransportError.ioFailure
        }

        guard total == expectedSize else {
            throw ReleaseTransportError.sizeMismatch
        }
        do {
            try FileManager.default.moveItem(at: tempURL, to: destination)
        } catch {
            throw ReleaseTransportError.ioFailure
        }
    }
}
