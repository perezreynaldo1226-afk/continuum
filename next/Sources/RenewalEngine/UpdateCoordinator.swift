// Reusable update discovery, download, and verification coordinator for Continuum Next.
// Designed for both iOS (e.g., Sentinel's Update button) and macOS (ContinuumNextMac).
//
// BOUNDARY: Strictly stops at returning a `VerifiedUpdateCandidate` with an exclusively
// staged, SHA-256-verified artifact URL and full trusted manifest context. Does NOT
// inspect ZIP internals (`ContainerEngine` owns that), sign, install, refresh, or auto-dispatch.

import ContinuumCore
import Foundation

// MARK: - Durable App/Channel-Scoped Accepted State

/// Persists monotonically accepted publisher key epochs and release floors per `(appIdentifier, channel)`.
/// Intentionally does NOT store or advance `installedSequence` (only authoritative install readback may).
public actor UpdateStateStore {
    public struct ScopeState: Codable, Equatable, Sendable {
        public var acceptedKeys: AcceptedKeys?
        public var acceptedRelease: AcceptedRelease?

        public init(acceptedKeys: AcceptedKeys? = nil, acceptedRelease: AcceptedRelease? = nil) {
            self.acceptedKeys = acceptedKeys
            self.acceptedRelease = acceptedRelease
        }
    }

    private struct Ledger: Codable {
        var schema = 1
        var scopes: [String: ScopeState] = [:]
    }

    static let maxBytes = 1024 * 1024
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    private static func key(appIdentifier: String, channel: String) -> String {
        "\(appIdentifier.lowercased())|\(channel)"
    }

    private func load() throws -> Ledger {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return Ledger() }
        let data = try UpdateArtifactVerifier.readBoundedRegularFile(at: fileURL, maxBytes: Self.maxBytes)
        guard let decoded = try? JSONDecoder().decode(Ledger.self, from: data), decoded.schema == 1 else {
            throw UpdateReleaseError.malformed
        }
        return decoded
    }

    private func save(_ ledger: Ledger) throws {
        let data = try JSONEncoder().encode(ledger)
        guard data.count <= Self.maxBytes else { throw UpdateReleaseError.tooLarge }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: fileURL, options: .atomic)
        #endif
    }

    public func state(appIdentifier: String, channel: String) throws -> ScopeState {
        try load().scopes[Self.key(appIdentifier: appIdentifier, channel: channel)] ?? ScopeState()
    }

    /// Monotonically compare-and-commits newly verified publisher keys (even on `.upToDate`).
    /// If the new epoch revoked the prior `acceptedRelease`'s publisher, clears `acceptedRelease`.
    @discardableResult
    public func commitKeys(
        appIdentifier: String,
        channel: String,
        keys: PublisherKeys
    ) throws -> ScopeState {
        var ledger = try load()
        let scopeKey = Self.key(appIdentifier: appIdentifier, channel: channel)
        var current = ledger.scopes[scopeKey] ?? ScopeState()
        try keys.accepted.follow(current.acceptedKeys)
        if let rel = current.acceptedRelease, !keys.accepted.publishers.contains(rel.publisher) {
            current.acceptedRelease = nil
        }
        current.acceptedKeys = keys.accepted
        ledger.scopes[scopeKey] = current
        try save(ledger)
        return current
    }

    /// Monotonically advances the accepted release floor for `(appIdentifier, channel)` only after
    /// verifying it does not roll back or conflict with the currently persisted release or key floor.
    @discardableResult
    public func commitAcceptedRelease(
        appIdentifier: String,
        channel: String,
        release: AcceptedRelease,
        keys: AcceptedKeys
    ) throws -> ScopeState {
        var ledger = try load()
        let scopeKey = Self.key(appIdentifier: appIdentifier, channel: channel)
        var current = ledger.scopes[scopeKey] ?? ScopeState()
        try keys.follow(current.acceptedKeys)
        guard release.sequence >= keys.releaseFloor else { throw UpdateReleaseError.rollback }
        if let prev = current.acceptedRelease {
            if keys.publishers.contains(prev.publisher) {
                guard release.sequence >= prev.sequence else { throw UpdateReleaseError.rollback }
                guard release.sequence > prev.sequence || release.digest == prev.digest else {
                    throw UpdateReleaseError.conflictingRelease
                }
            }
        }
        current.acceptedKeys = keys
        current.acceptedRelease = release
        ledger.scopes[scopeKey] = current
        try save(ledger)
        return current
    }
}

// MARK: - Results & Verified Candidate

public struct UpdateCheckOutcome: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case upToDate(installedSequence: Int)
        case updateAvailable(VerifiedRelease)
    }

    public let status: Status
    public let acceptedKeys: AcceptedKeys
    public let artifactRef: ReleaseResourceRef

    public init(status: Status, acceptedKeys: AcceptedKeys, artifactRef: ReleaseResourceRef) {
        self.status = status
        self.acceptedKeys = acceptedKeys
        self.artifactRef = artifactRef
    }
}

/// Verified artifact and full trusted manifest context ready to hand to
/// `ContainerEngine.inspect(candidate.stagedArtifactURL)` → `SigningEngine` → `ConnectEngine`.
/// Initializer is `internal` so external callers cannot forge installation authority.
public struct VerifiedUpdateCandidate: Equatable, Sendable {
    public let appIdentifier: String
    public let channel: String
    public let release: VerifiedRelease
    public let acceptedKeys: AcceptedKeys
    /// Exclusively created private staged file verified with `O_NOFOLLOW`, exact size, and SHA-256.
    public let stagedArtifactURL: URL
    public let artifact: PackageDigest
    public let verifiedAt: Date

    public var coreManifest: ReleaseManifest { release.asCoreReleaseManifest }
    public var authenticatedNotes: [String] { release.manifest.notes }
    public var acceptedRelease: AcceptedRelease { release.accepted }

    internal init(
        appIdentifier: String,
        channel: String,
        release: VerifiedRelease,
        acceptedKeys: AcceptedKeys,
        stagedArtifactURL: URL,
        artifact: PackageDigest,
        verifiedAt: Date
    ) {
        self.appIdentifier = appIdentifier
        self.channel = channel
        self.release = release
        self.acceptedKeys = acceptedKeys
        self.stagedArtifactURL = stagedArtifactURL
        self.artifact = artifact
        self.verifiedAt = verifiedAt
    }
}

// MARK: - Coordinator

public actor UpdateCoordinator {
    private let root: UpdateRoot
    private let transport: any ReleaseTransport
    private let stateStore: UpdateStateStore
    private var inFlight = false

    public init(root: UpdateRoot, transport: any ReleaseTransport, stateStore: UpdateStateStore) {
        self.root = root
        self.transport = transport
        self.stateStore = stateStore
    }

    private func beginExclusive() throws {
        guard !inFlight else { throw UpdateReleaseError.busy }
        inFlight = true
    }

    private func endExclusive() {
        inFlight = false
    }

    /// Resolves a stable channel discovery pointer JSON into a `ReleaseFeedConfig`.
    public func discoverFeed(
        pointerRef: ReleaseResourceRef,
        expectedAppIdentifier: String,
        expectedChannel: String
    ) async throws -> ReleaseFeedConfig {
        let data = try await transport.fetchMetadata(pointerRef, maxBytes: ChannelFeedPointer.maxBytes)
        guard let pointer = try? JSONDecoder().decode(ChannelFeedPointer.self, from: data) else {
            throw UpdateReleaseError.malformed
        }
        return try pointer.toFeedConfig(
            expectedAppIdentifier: expectedAppIdentifier,
            expectedChannel: expectedChannel
        )
    }

    /// Resolves a GitHub Releases `/releases/latest` endpoint into a `ReleaseFeedConfig`
    /// using `GitHubReleasesIndex` (credential-free, HTTPS-only, allowlisted hosts).
    public func discoverGitHubRelease(
        owner: String,
        repository: String,
        appIdentifier: String,
        channel: String,
        pointerAssetName: String = "channel-feed.json",
        keyListAssetName: String = "keys.json",
        manifestAssetName: String = "manifest.json",
        artifactAssetName: String? = nil,
        allowedHosts: Set<String> = GitHubReleaseTransport.defaultAllowedHosts
    ) async throws -> ReleaseFeedConfig {
        let releaseURL = try GitHubReleasesIndex.latestReleaseAPIURL(owner: owner, repository: repository)
        let data = try await transport.fetchMetadata(.remoteHTTPS(releaseURL), maxBytes: UpdateTrust.maxBytes)
        let resolved = try GitHubReleasesIndex.parseRelease(
            data: data,
            appIdentifier: appIdentifier,
            channel: channel,
            pointerAssetName: pointerAssetName,
            keyListAssetName: keyListAssetName,
            manifestAssetName: manifestAssetName,
            artifactAssetName: artifactAssetName,
            allowedHosts: allowedHosts
        )
        if let feedPointer = resolved.feedPointer {
            return try feedPointer.toFeedConfig(
                expectedAppIdentifier: appIdentifier,
                expectedChannel: channel
            )
        }
        if let pointerRef = resolved.pointerRef {
            return try await discoverFeed(
                pointerRef: pointerRef,
                expectedAppIdentifier: appIdentifier,
                expectedChannel: channel
            )
        }
        throw ReleaseTransportError.invalidResource
    }

    /// Removes stale `.verified.ipa` files from `directory`, optionally keeping one active candidate.
    public func cleanupStagedArtifacts(in directory: URL, keeping keepURL: URL? = nil) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        let keptPath = keepURL?.standardizedFileURL.path
        let items = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for item in items where item.lastPathComponent.hasSuffix(".verified.ipa") {
            if item.standardizedFileURL.path != keptPath {
                try? fm.removeItem(at: item)
            }
        }
    }

    /// Discovers and verifies the release in `feed` against durable `UpdateStateStore` state.
    /// Persists newly authenticated `acceptedKeys` epochs monotonically even on `.upToDate`,
    /// without advancing `installedSequence`.
    public func checkForUpdate(
        feed: ReleaseFeedConfig,
        installedSequence: Int,
        os: OperatingSystemVersion,
        now: Date = Date()
    ) async throws -> UpdateCheckOutcome {
        try beginExclusive()
        defer { endExclusive() }
        guard installedSequence >= 0 else {
            throw UpdateReleaseError.invalid("installed sequence")
        }

        let stored = try await stateStore.state(appIdentifier: feed.appIdentifier, channel: feed.channel)
        let keyListBytes = try await transport.fetchMetadata(feed.keyListRef, maxBytes: UpdateRoot.maxBytes)
        let publisherKeys = try root.verify(keyListBytes, accepted: stored.acceptedKeys, now: now)

        // Compare-and-commit newly verified key epoch even if the release ends up upToDate.
        let updatedScope = try await stateStore.commitKeys(
            appIdentifier: feed.appIdentifier,
            channel: feed.channel,
            keys: publisherKeys
        )

        let manifestBytes = try await transport.fetchMetadata(feed.manifestRef, maxBytes: UpdateTrust.maxBytes)
        let trust = UpdateTrust(
            publishers: publisherKeys,
            channel: feed.channel,
            appIdentifier: feed.appIdentifier
        )
        let verified = try trust.verify(manifestBytes, accepted: updatedScope.acceptedRelease, os: os, now: now)

        if verified.manifest.sequence < installedSequence {
            throw UpdateReleaseError.rollback
        }
        if verified.manifest.sequence == installedSequence {
            return UpdateCheckOutcome(
                status: .upToDate(installedSequence: installedSequence),
                acceptedKeys: publisherKeys.accepted,
                artifactRef: feed.artifactRef
            )
        }
        return UpdateCheckOutcome(
            status: .updateAvailable(verified),
            acceptedKeys: publisherKeys.accepted,
            artifactRef: feed.artifactRef
        )
    }

    /// Re-fetches the fresh key list, re-checks against durable `UpdateStateStore` revocation/floor,
    /// streams the artifact into an exclusively created private file with progress & cancellation,
    /// verifies exact size + SHA-256, and deletes the staged file on any error.
    public func downloadAndVerify(
        feed: ReleaseFeedConfig,
        release: VerifiedRelease,
        stagingDirectory: URL,
        os: OperatingSystemVersion,
        now: Date = Date(),
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> VerifiedUpdateCandidate {
        try beginExclusive()
        defer { endExclusive() }

        guard release.manifest.appIdentifier.lowercased() == feed.appIdentifier.lowercased() else {
            throw UpdateReleaseError.wrongApp
        }
        guard release.manifest.channel == feed.channel else {
            throw UpdateReleaseError.wrongChannel
        }

        // Re-fetch fresh key list so a newly revoked key or raised release floor blocks download.
        let stored = try await stateStore.state(appIdentifier: feed.appIdentifier, channel: feed.channel)
        let freshKeyBytes = try await transport.fetchMetadata(feed.keyListRef, maxBytes: UpdateRoot.maxBytes)
        let freshKeys = try root.verify(freshKeyBytes, accepted: stored.acceptedKeys, now: now)
        let updatedScope = try await stateStore.commitKeys(
            appIdentifier: feed.appIdentifier,
            channel: feed.channel,
            keys: freshKeys
        )

        let trust = UpdateTrust(
            publishers: freshKeys,
            channel: feed.channel,
            appIdentifier: feed.appIdentifier
        )
        let rechecked = try trust.verify(release.file, accepted: updatedScope.acceptedRelease, os: os, now: now)

        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let stagedURL = stagingDirectory.appendingPathComponent("\(UUID().uuidString).ipa")

        do {
            try await transport.downloadArtifact(
                feed.artifactRef,
                to: stagedURL,
                expectedSize: rechecked.manifest.artifact.size,
                onProgress: onProgress
            )
            try UpdateArtifactVerifier.verifyFile(
                at: stagedURL,
                expected: rechecked.manifest.artifact,
                checkCancelled: { try Task.checkCancellation() }
            )
        } catch {
            try? FileManager.default.removeItem(at: stagedURL)
            throw error
        }

        return VerifiedUpdateCandidate(
            appIdentifier: rechecked.manifest.appIdentifier,
            channel: rechecked.manifest.channel,
            release: rechecked,
            acceptedKeys: freshKeys.accepted,
            stagedArtifactURL: stagedURL,
            artifact: rechecked.manifest.artifact,
            verifiedAt: now
        )
    }

    /// Revalidates a candidate immediately before planning/signing/install handoff:
    /// checks freshly fetched keys + durable floor, re-hashes the staged file, and binds
    /// `ContainerEngine`'s inspected `PackageReport` to the full signed manifest.
    public func revalidateCandidate(
        _ candidate: VerifiedUpdateCandidate,
        feed: ReleaseFeedConfig,
        inspectedPackage report: PackageReport,
        os: OperatingSystemVersion,
        now: Date = Date()
    ) async throws -> VerifiedUpdateCandidate {
        try beginExclusive()
        defer { endExclusive() }

        guard candidate.appIdentifier.lowercased() == feed.appIdentifier.lowercased() else {
            throw UpdateReleaseError.wrongApp
        }
        guard candidate.channel == feed.channel else {
            throw UpdateReleaseError.wrongChannel
        }

        let stored = try await stateStore.state(appIdentifier: feed.appIdentifier, channel: feed.channel)
        let freshKeyBytes = try await transport.fetchMetadata(feed.keyListRef, maxBytes: UpdateRoot.maxBytes)
        let freshKeys = try root.verify(freshKeyBytes, accepted: stored.acceptedKeys, now: now)
        let updatedScope = try await stateStore.commitKeys(
            appIdentifier: feed.appIdentifier,
            channel: feed.channel,
            keys: freshKeys
        )

        let trust = UpdateTrust(publishers: freshKeys, channel: feed.channel, appIdentifier: feed.appIdentifier)
        let rechecked = try trust.verify(candidate.release.file, accepted: updatedScope.acceptedRelease, os: os, now: now)

        try UpdateArtifactVerifier.verifyFile(
            at: candidate.stagedArtifactURL,
            expected: rechecked.manifest.artifact,
            checkCancelled: { try Task.checkCancellation() }
        )
        try Self.verifyPackageBinding(manifest: rechecked.manifest, report: report)

        return VerifiedUpdateCandidate(
            appIdentifier: rechecked.manifest.appIdentifier,
            channel: rechecked.manifest.channel,
            release: rechecked,
            acceptedKeys: freshKeys.accepted,
            stagedArtifactURL: candidate.stagedArtifactURL,
            artifact: rechecked.manifest.artifact,
            verifiedAt: now
        )
    }

    /// Confirms the actual inspected package (from `ContainerEngine.inspect`) matches the
    /// full signed manifest digest, host identity, version, and extension layout.
    public static func verifyPackageBinding(manifest: UpdateReleaseManifest, report: PackageReport) throws {
        guard report.digest == manifest.artifact else {
            throw UpdateReleaseError.packageMismatch("Package digest does not match signed manifest artifact.")
        }
        guard let hostPart = report.parts.first(where: { $0.kind == .app }) else {
            throw UpdateReleaseError.packageMismatch("Inspected package is missing the host app bundle.")
        }
        guard hostPart.identifier.lowercased() == manifest.appIdentifier.lowercased() else {
            throw UpdateReleaseError.packageMismatch("Host bundle identifier does not match signed manifest.")
        }
        if let actualVersion = hostPart.version, actualVersion != manifest.version {
            throw UpdateReleaseError.packageMismatch("Host app version (\(actualVersion)) does not match signed manifest (\(manifest.version)).")
        }

        let actualByPath = Dictionary(
            uniqueKeysWithValues: report.parts
                .filter { $0.kind == .app || $0.kind == .appExtension }
                .map { ($0.path.lowercased(), $0) }
        )
        for expectedPart in manifest.bundles {
            let key = expectedPart.path.lowercased()
            if let actual = actualByPath[key] {
                guard actual.identifier.lowercased() == expectedPart.identifier.lowercased() else {
                    throw UpdateReleaseError.packageMismatch("Bundle identifier mismatch at \(expectedPart.path).")
                }
            } else if expectedPart.required ?? true {
                throw UpdateReleaseError.packageMismatch("Required bundle missing at \(expectedPart.path).")
            }
        }

        let allowedPaths = Set(manifest.bundles.map { $0.path.lowercased() })
        for ext in report.parts where ext.kind == .appExtension {
            if !allowedPaths.contains(ext.path.lowercased()) {
                throw UpdateReleaseError.packageMismatch("Unlisted extension present at \(ext.path).")
            }
        }
    }
}
