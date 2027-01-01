// Isolated Mac test bench: real IPA readers and update pipeline, no device or account operations.
import ContainerEngine
import ContinuumCore
import CryptoKit
import Foundation
import LibraryEngine
import RenewalEngine
import SigningEngine

public enum SentinelUpdateLabError: Error, Equatable, Sendable {
    case wrongFixture
    case unexpectedResult
}

public struct SentinelUpdateLabResult: Equatable, Sendable {
    public let versionBefore: String
    public let versionAfter: String
    public let originalDigest: PackageDigest
    public let candidateDigest: PackageDigest
    public let stableIdentifier: String
    public let authenticatedNotes: [String]
    public let receipt: InstallReceipt
}

/// A rehearsal only: generates disposable release-metadata keys, never an Apple signing key.
/// The isolated catalog contains a synthetic prior installation; it does not represent a device.
public enum SentinelUpdateLab {
    public static let identifier = "org.continuum.next.sentinel"
    private static let channel = "sentinel-fixture"
    private static let team = "LABTEAM001"

    private struct KeyList: Encodable {
        let schema = 1
        let epoch = 1
        let releaseFloor = 0
        let expiresAt: Date
        let keys: [PublisherKeys.Key]
    }

    private static func envelope(_ payload: Data, key: Curve25519.Signing.PrivateKey,
                                 id: String, context: Data) throws -> Data {
        try JSONEncoder().encode(SignedFile(keyID: id, payload: payload,
            signature: key.signature(for: context + payload)))
    }

    public static func run(original: URL, update: URL, now: Date = Date()) async throws -> SentinelUpdateLabResult {
        let container = ContainerEngine()
        let old = try container.inspect(original)
        let new = try container.inspect(update)
        guard old.app.identifier == identifier, new.app.identifier == identifier,
              old.app.version == "1.0", new.app.version == "1.1",
              old.parts.count == 1, new.parts.count == 1,
              old.digest != new.digest,
              case .success? = container.assess(old)[.native],
              case .success? = container.assess(new)[.native] else {
            throw SentinelUpdateLabError.wrongFixture
        }

        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("continuum-sentinel-lab-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }

        let catalog = AppCatalogStore(fileURL: dir.appendingPathComponent("catalog.json"))
        let importer = LibraryImporter(container: container, catalog: catalog,
            packagesDirectory: dir.appendingPathComponent("packages", isDirectory: true))
        let initial = try await importer.importPackage(at: original, preferredMode: .native, at: now)
        guard initial.report.digest == old.digest else { throw SentinelUpdateLabError.unexpectedResult }
        let device = DeviceRecord.ID("offline-sentinel-fixture")
        let previousIdentifier = "\(identifier).\(team)"
        let prior = Installation(device: device, installedIdentifier: previousIdentifier, team: team,
            installedAt: now, expiresAt: now.addingTimeInterval(7 * 86400), data: .nativeContainer)
        try await catalog.recordInstallation(prior, for: initial.entry.id, at: now, expectedSource: old.digest)

        let root = Curve25519.Signing.PrivateKey()
        let publisher = Curve25519.Signing.PrivateKey()
        let keysURL = dir.appendingPathComponent("keys.json")
        let manifestURL = dir.appendingPathComponent("manifest.json")
        let pointerURL = dir.appendingPathComponent("channel.json")
        let keyList = KeyList(expiresAt: now.addingTimeInterval(3600),
            keys: [PublisherKeys.Key(id: "fixture-publisher", publicKey: publisher.publicKey.rawRepresentation,
                channels: [channel], validFrom: now.addingTimeInterval(-60), validUntil: now.addingTimeInterval(3600))])
        try envelope(JSONEncoder().encode(keyList), key: root, id: "fixture-root", context: UpdateRoot.context).write(to: keysURL)
        let manifest = UpdateReleaseManifest(appIdentifier: identifier, channel: channel, sequence: 2,
            version: "1.1", build: "2", minimumOS: "16.0", expiresAt: now.addingTimeInterval(3600),
            artifact: new.digest, bundles: [ReleaseBundlePart(path: "", identifier: identifier, required: true)],
            notes: ["Offline Sentinel 1.1 fixture — no real installation."])
        try envelope(JSONEncoder().encode(manifest), key: publisher, id: "fixture-publisher", context: UpdateTrust.context).write(to: manifestURL)
        let pointer = ChannelFeedPointer(appIdentifier: identifier, channel: channel, keyListRef: .localFile(keysURL),
            manifestRef: .localFile(manifestURL), artifactRef: .localFile(update))
        try JSONEncoder().encode(pointer).write(to: pointerURL)

        let coordinator = UpdateCoordinator(root: UpdateRoot(keys: ["fixture-root": root.publicKey.rawRepresentation]),
            transport: LocalFixtureTransport(), stateStore: UpdateStateStore(fileURL: dir.appendingPathComponent("trust.json")))
        let os = OperatingSystemVersion(majorVersion: 16, minorVersion: 0, patchVersion: 0)
        let feed = try await coordinator.discoverFeed(pointerRef: .localFile(pointerURL),
            expectedAppIdentifier: identifier, expectedChannel: channel)
        let check = try await coordinator.checkForUpdate(feed: feed, installedSequence: 1, os: os, now: now)
        guard case .updateAvailable(let release) = check.status else { throw SentinelUpdateLabError.unexpectedResult }
        let candidate = try await coordinator.downloadAndVerify(feed: feed, release: release,
            stagingDirectory: dir.appendingPathComponent("staging", isDirectory: true), os: os, now: now)
        let report = try container.inspect(candidate.stagedArtifactURL)
        let verified = try await coordinator.revalidateCandidate(candidate, feed: feed, inspectedPackage: report, os: os, now: now)
        let input = SignedUpdatePackage(channel: verified.channel, sequence: verified.release.manifest.sequence,
            expectedBundleIdentifier: verified.appIdentifier, expectedDigest: verified.artifact,
            stagedArtifactURL: verified.stagedArtifactURL, authenticatedNotes: verified.authenticatedNotes)
        let prepared = try await SignedUpdatePlanner(importer: importer, signer: SigningEngine()).prepareInstallPlan(
            for: input, device: device, team: team, preferredMode: .native, transport: .network, at: now)
        let saved = try await catalog.entry(id: initial.entry.id)
        guard prepared.entry.id == initial.entry.id, saved?.record.source == new.digest,
              saved?.record.installations == [prior], saved?.origin == .signedUpdate(channel: channel, sequence: 2),
              prepared.plan.replacesExisting, prepared.plan.signedPackage == nil,
              prepared.plan.source == new.digest, prepared.plan.parts.count == 1,
              prepared.plan.parts.first?.installedIdentifier == previousIdentifier,
              prepared.receipt.outcome == .notDispatched, prepared.receipt.readBack.isEmpty else {
            throw SentinelUpdateLabError.unexpectedResult
        }
        return SentinelUpdateLabResult(versionBefore: "1.0", versionAfter: "1.1",
            originalDigest: old.digest, candidateDigest: new.digest, stableIdentifier: previousIdentifier,
            authenticatedNotes: prepared.authenticatedNotes, receipt: prepared.receipt)
    }
}
