// Reusable update discovery, download, and verification coordinator for Continuum Next.
// Designed for both iOS (e.g., Sentinel's Update button) and macOS (ContinuumNextMac).
//
// BOUNDARY: Strictly stops at returning a `VerifiedUpdateCandidate` with a privately
// staged, SHA-256-verified artifact URL and authenticated release metadata. It does NOT
// inspect ZIP internals (ContainerEngine's job), sign, install, refresh, or auto-dispatch.

import ContinuumCore
import Foundation

public struct UpdateCheckOutcome: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case upToDate(installedSequence: Int)
        case updateAvailable(VerifiedRelease)
    }

    public let status: Status
    /// Root-authenticated publisher key list verified during this check.
    /// Callers should persist `acceptedKeys` monotonically after accepting an update.
    public let acceptedKeys: AcceptedKeys
    /// Source pointer for the artifact associated with this feed entry.
    public let artifactRef: ReleaseResourceRef

    public init(status: Status, acceptedKeys: AcceptedKeys, artifactRef: ReleaseResourceRef) {
        self.status = status
        self.acceptedKeys = acceptedKeys
        self.artifactRef = artifactRef
    }
}

/// Verified artifact and authenticated release record ready to hand to
/// `ContainerEngine.inspect(candidate.stagedArtifactURL)` → `SigningEngine` → `ConnectEngine`.
public struct VerifiedUpdateCandidate: Equatable, Sendable {
    public let appIdentifier: String
    public let release: VerifiedRelease
    public let acceptedKeys: AcceptedKeys
    /// Private staged file verified as regular (`O_NOFOLLOW`, `st_nlink == 1`) with exact size and SHA-256.
    public let stagedArtifactURL: URL
    public let artifact: PackageDigest
    public let verifiedAt: Date

    public var coreManifest: ReleaseManifest { release.asCoreReleaseManifest }
    public var authenticatedNotes: [String] { release.manifest.notes }
    public var acceptedRelease: AcceptedRelease { release.accepted }

    public init(
        appIdentifier: String,
        release: VerifiedRelease,
        acceptedKeys: AcceptedKeys,
        stagedArtifactURL: URL,
        artifact: PackageDigest,
        verifiedAt: Date
    ) {
        self.appIdentifier = appIdentifier
        self.release = release
        self.acceptedKeys = acceptedKeys
        self.stagedArtifactURL = stagedArtifactURL
        self.artifact = artifact
        self.verifiedAt = verifiedAt
    }
}

public actor UpdateCoordinator {
    private let root: UpdateRoot
    private let transport: any ReleaseTransport

    public init(root: UpdateRoot, transport: any ReleaseTransport) {
        self.root = root
        self.transport = transport
    }

    /// Discovers and verifies the release listed in `feed`, comparing its signed `sequence`
    /// against `installedSequence` and anti-rollback floor (`acceptedRelease` / `acceptedKeys`).
    public func checkForUpdate(
        feed: ReleaseFeedConfig,
        installedSequence: Int,
        acceptedKeys: AcceptedKeys? = nil,
        acceptedRelease: AcceptedRelease? = nil,
        os: OperatingSystemVersion,
        now: Date = Date()
    ) async throws -> UpdateCheckOutcome {
        guard installedSequence >= 0 else {
            throw UpdateReleaseError.invalid("installed sequence")
        }

        let keyListBytes = try await transport.fetchMetadata(feed.keyListRef, maxBytes: UpdateRoot.maxBytes)
        let publisherKeys = try root.verify(keyListBytes, accepted: acceptedKeys, now: now)

        let manifestBytes = try await transport.fetchMetadata(feed.manifestRef, maxBytes: UpdateTrust.maxBytes)
        let trust = UpdateTrust(
            publishers: publisherKeys,
            channel: feed.channel,
            appIdentifier: feed.appIdentifier
        )
        let verified = try trust.verify(manifestBytes, accepted: acceptedRelease, os: os, now: now)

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

    /// Re-verifies the signed key list and manifest freshness, downloads the artifact into a
    /// unique private staging file, verifies regular-file status + exact size + exact SHA-256,
    /// and deletes the staged file on any verification failure.
    public func downloadAndVerify(
        release: VerifiedRelease,
        acceptedKeys: AcceptedKeys,
        artifactRef: ReleaseResourceRef,
        stagingDirectory: URL,
        os: OperatingSystemVersion,
        now: Date = Date()
    ) async throws -> VerifiedUpdateCandidate {
        // Re-verify publisher keys and manifest right before downloading (guards against expiry/revocation).
        let currentKeys = try root.verify(acceptedKeys.file, accepted: acceptedKeys, now: now)
        let trust = UpdateTrust(
            publishers: currentKeys,
            channel: release.manifest.channel,
            appIdentifier: release.manifest.appIdentifier
        )
        let rechecked = try trust.verify(release.file, accepted: release.accepted, os: os, now: now)

        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let stagedURL = stagingDirectory.appendingPathComponent("\(UUID().uuidString).ipa")

        do {
            try await transport.downloadArtifact(
                artifactRef,
                to: stagedURL,
                expectedSize: rechecked.manifest.artifact.size
            )
            try UpdateArtifactVerifier.verifyFile(at: stagedURL, expected: rechecked.manifest.artifact)
        } catch {
            try? FileManager.default.removeItem(at: stagedURL)
            throw error
        }

        return VerifiedUpdateCandidate(
            appIdentifier: rechecked.manifest.appIdentifier,
            release: rechecked,
            acceptedKeys: currentKeys.accepted,
            stagedArtifactURL: stagedURL,
            artifact: rechecked.manifest.artifact,
            verifiedAt: now
        )
    }
}
