import ContinuumCore
import CryptoKit
import Foundation
import XCTest
@testable import RenewalEngine

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var events: [(Int64, Int64?)] = []

    func record(_ done: Int64, _ expected: Int64?) {
        lock.lock()
        events.append((done, expected))
        lock.unlock()
    }
}

final class UpdateSubsystemTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 2_000_000_000)
    private static let ios17 = OperatingSystemVersion(majorVersion: 17, minorVersion: 0, patchVersion: 0)
    private static let ios15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0)
    private static let sentinelID = "com.continuum.sentinel"

    private func makeSignedFile(
        payload: Data,
        key: Curve25519.Signing.PrivateKey,
        id: String,
        context: Data
    ) throws -> Data {
        let sig = try key.signature(for: context + payload)
        return try JSONEncoder().encode(SignedFile(keyID: id, payload: payload, signature: sig))
    }

    private func makeKeyList(
        owner: Curve25519.Signing.PrivateKey,
        rootID: String = "root1",
        keys: [(id: String, key: Curve25519.Signing.PrivateKey, channels: Set<String>, from: TimeInterval, until: TimeInterval)],
        epoch: Int = 1,
        releaseFloor: Int = 0,
        expiresOffset: TimeInterval = 3600
    ) throws -> Data {
        let keyObjects: [[String: Any]] = keys.map { item in
            [
                "id": item.id,
                "publicKey": item.key.publicKey.rawRepresentation.base64EncodedString(),
                "channels": Array(item.channels).sorted(),
                "validFrom": Self.now.addingTimeInterval(item.from).timeIntervalSinceReferenceDate,
                "validUntil": Self.now.addingTimeInterval(item.until).timeIntervalSinceReferenceDate,
            ]
        }
        let payload = try JSONSerialization.data(withJSONObject: [
            "schema": 1,
            "epoch": epoch,
            "releaseFloor": releaseFloor,
            "expiresAt": Self.now.addingTimeInterval(expiresOffset).timeIntervalSinceReferenceDate,
            "keys": keyObjects,
        ], options: .sortedKeys)
        return try makeSignedFile(payload: payload, key: owner, id: rootID, context: UpdateRoot.context)
    }

    private func makeManifest(
        appIdentifier: String = sentinelID,
        channel: String = "sentinel-fixture",
        sequence: Int = 2,
        version: String = "1.1",
        build: String = "11",
        minimumOS: String = "16.0",
        expiresOffset: TimeInterval = 86_400,
        artifactBytes: Data,
        notes: [String] = ["Sentinel 1.1 fixture release", "Preserves local data token check"],
        bundles: [ReleaseBundlePart]? = nil
    ) throws -> Data {
        let digest = PackageDigest(size: artifactBytes.count, sha256: updateHex(SHA256.hash(data: artifactBytes)))
        let parts = bundles ?? [ReleaseBundlePart(path: "", identifier: appIdentifier, required: true)]
        let manifest = UpdateReleaseManifest(
            appIdentifier: appIdentifier,
            channel: channel,
            sequence: sequence,
            version: version,
            build: build,
            minimumOS: minimumOS,
            expiresAt: Self.now.addingTimeInterval(expiresOffset),
            artifact: digest,
            bundles: parts,
            notes: notes,
            sources: ["continuum": String(repeating: "a", count: 40)]
        )
        return try JSONEncoder().encode(manifest)
    }

    private func makePackageReport(
        digest: PackageDigest,
        appIdentifier: String = sentinelID,
        version: String? = "1.1",
        extraExtensions: [PackageReport.Part] = []
    ) -> PackageReport {
        let host = PackageReport.Part(
            kind: .app,
            path: "",
            identifier: appIdentifier,
            executable: "Sentinel",
            version: version,
            minimumOS: "16.0",
            architectures: ["arm64"],
            encrypted: false,
            signed: false,
            entitlementKeys: []
        )
        return PackageReport(
            digest: digest,
            appFolder: "Sentinel.app",
            name: "Sentinel",
            parts: [host] + extraExtensions,
            notes: []
        )
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("continuum-update-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - 1. End-to-End Sentinel 1.0 -> 1.1 Discovery, Progress, Verification & Binding

    func testSentinel10To11DiscoveryProgressAndRevalidation() async throws {
        let dir = try makeTempDir()
        let owner = Curve25519.Signing.PrivateKey()
        let publisher = Curve25519.Signing.PrivateKey()
        let root = UpdateRoot(keys: ["root1": owner.publicKey.rawRepresentation])

        let artifactBytes = Data(repeating: 0x5A, count: 96 * 1024) // > 64 KiB for multi-chunk progress
        let keyListData = try makeKeyList(
            owner: owner,
            keys: [("rel1", publisher, ["sentinel-fixture"], -60, 3600)]
        )
        let manifestPayload = try makeManifest(artifactBytes: artifactBytes)
        let signedManifest = try makeSignedFile(
            payload: manifestPayload,
            key: publisher,
            id: "rel1",
            context: UpdateTrust.context
        )

        let keysURL = dir.appendingPathComponent("keys.signed.json")
        let manifestURL = dir.appendingPathComponent("sentinel-1.1.manifest.json")
        let artifactURL = dir.appendingPathComponent("sentinel-1.1.ipa")
        let pointerURL = dir.appendingPathComponent("channel.json")
        let stateURL = dir.appendingPathComponent("update-state.json")
        let stagingDir = dir.appendingPathComponent("staging", isDirectory: true)

        try keyListData.write(to: keysURL)
        try signedManifest.write(to: manifestURL)
        try artifactBytes.write(to: artifactURL)
        let pointer = ChannelFeedPointer(
            appIdentifier: Self.sentinelID,
            channel: "sentinel-fixture",
            keyListRef: .localFile(keysURL),
            manifestRef: .localFile(manifestURL),
            artifactRef: .localFile(artifactURL)
        )
        try JSONEncoder().encode(pointer).write(to: pointerURL)

        let store = UpdateStateStore(fileURL: stateURL)
        let coordinator = UpdateCoordinator(root: root, transport: LocalFixtureTransport(), stateStore: store)

        let feed = try await coordinator.discoverFeed(
            pointerRef: .localFile(pointerURL),
            expectedAppIdentifier: Self.sentinelID,
            expectedChannel: "sentinel-fixture"
        )

        let check = try await coordinator.checkForUpdate(feed: feed, installedSequence: 1, os: Self.ios17, now: Self.now)
        guard case .updateAvailable(let verified) = check.status else {
            return XCTFail("Expected updateAvailable, got \(check.status)")
        }
        XCTAssertEqual(verified.manifest.version, "1.1")
        XCTAssertEqual(verified.asCoreReleaseManifest.notes, ["Sentinel 1.1 fixture release", "Preserves local data token check"])

        let recorder = ProgressRecorder()
        let candidate = try await coordinator.downloadAndVerify(
            feed: feed,
            release: verified,
            stagingDirectory: stagingDir,
            os: Self.ios17,
            now: Self.now,
            onProgress: { done, expected in recorder.record(done, expected) }
        )
        XCTAssertGreaterThanOrEqual(recorder.events.count, 2, "Streaming copy should emit multiple progress updates")
        XCTAssertEqual(recorder.events.last?.0, Int64(artifactBytes.count))

        // Revalidation with matching PackageReport succeeds.
        let goodReport = makePackageReport(digest: candidate.artifact)
        let revalidated = try await coordinator.revalidateCandidate(
            candidate,
            feed: feed,
            inspectedPackage: goodReport,
            os: Self.ios17,
            now: Self.now
        )
        XCTAssertEqual(revalidated.appIdentifier, Self.sentinelID)

        // Mismatching host ID, version, or unlisted extension rejected.
        let wrongHost = makePackageReport(digest: candidate.artifact, appIdentifier: "com.evil.other")
        XCTAssertThrowsError(try UpdateCoordinator.verifyPackageBinding(manifest: verified.manifest, report: wrongHost))
        let wrongVersion = makePackageReport(digest: candidate.artifact, version: "9.9")
        XCTAssertThrowsError(try UpdateCoordinator.verifyPackageBinding(manifest: verified.manifest, report: wrongVersion))
        let unlistedExt = PackageReport.Part(
            kind: .appExtension, path: "PlugIns/Extra.appex", identifier: "\(Self.sentinelID).Extra",
            executable: "Extra", version: "1.1", minimumOS: "16.0", architectures: ["arm64"],
            encrypted: false, signed: false, entitlementKeys: []
        )
        let withExtra = makePackageReport(digest: candidate.artifact, extraExtensions: [unlistedExt])
        XCTAssertThrowsError(try UpdateCoordinator.verifyPackageBinding(manifest: verified.manifest, report: withExtra))

        // Post-verification file replacement rejected by revalidateCandidate.
        let replaced = Data(repeating: 0xEE, count: artifactBytes.count)
        try replaced.write(to: candidate.stagedArtifactURL)
        do {
            _ = try await coordinator.revalidateCandidate(
                candidate, feed: feed, inspectedPackage: goodReport, os: Self.ios17, now: Self.now
            )
            XCTFail("Expected artifactWrongHash after post-verification file replacement")
        } catch let err as UpdateReleaseError {
            XCTAssertEqual(err, .artifactWrongHash)
        }
    }

    // MARK: - 2. Fresh Key Revocation, Raised Floor & Monotonic upToDate Commit

    func testFreshRevocationAndRaisedFloorRejectOldCandidate() async throws {
        let dir = try makeTempDir()
        let owner = Curve25519.Signing.PrivateKey()
        let rel1 = Curve25519.Signing.PrivateKey()
        let rel2 = Curve25519.Signing.PrivateKey()
        let root = UpdateRoot(keys: ["root1": owner.publicKey.rawRepresentation])

        let artifact = Data("sentinel-v2-bytes".utf8)
        let keysURL = dir.appendingPathComponent("keys.json")
        let manifestURL = dir.appendingPathComponent("manifest.json")
        let artifactURL = dir.appendingPathComponent("sentinel.ipa")
        let stateURL = dir.appendingPathComponent("state.json")
        let stagingDir = dir.appendingPathComponent("staging", isDirectory: true)

        try makeKeyList(owner: owner, keys: [("rel1", rel1, ["sentinel-fixture"], -60, 3600)], epoch: 1, releaseFloor: 0).write(to: keysURL)
        try makeSignedFile(payload: try makeManifest(sequence: 2, artifactBytes: artifact), key: rel1, id: "rel1", context: UpdateTrust.context).write(to: manifestURL)
        try artifact.write(to: artifactURL)

        let feed = ReleaseFeedConfig(
            appIdentifier: Self.sentinelID,
            channel: "sentinel-fixture",
            keyListRef: .localFile(keysURL),
            manifestRef: .localFile(manifestURL),
            artifactRef: .localFile(artifactURL)
        )
        let store = UpdateStateStore(fileURL: stateURL)
        let coordinator = UpdateCoordinator(root: root, transport: LocalFixtureTransport(), stateStore: store)

        // Check sees v2 signed by rel1 (epoch 1).
        let check1 = try await coordinator.checkForUpdate(feed: feed, installedSequence: 1, os: Self.ios17, now: Self.now)
        guard case .updateAvailable(let v2) = check1.status else { return XCTFail("Expected updateAvailable") }

        // Publish epoch 2 revoking rel1 (only rel2 listed, releaseFloor: 3).
        let epoch2Bytes = try makeKeyList(
            owner: owner,
            keys: [("rel2", rel2, ["sentinel-fixture"], -60, 3600)],
            epoch: 2,
            releaseFloor: 3
        )
        try epoch2Bytes.write(to: keysURL)

        // downloadAndVerify MUST re-fetch keysURL and reject the previously verified v2 candidate!
        do {
            _ = try await coordinator.downloadAndVerify(
                feed: feed, release: v2, stagingDirectory: stagingDir, os: Self.ios17, now: Self.now
            )
            XCTFail("Expected rejection after key revocation")
        } catch let err as UpdateReleaseError {
            XCTAssertEqual(err, .unknownKey)
        }

        // Even an upToDate check persists epoch 2 monotonically.
        let v3Manifest = try makeSignedFile(
            payload: try makeManifest(sequence: 3, version: "1.2", build: "12", artifactBytes: artifact),
            key: rel2, id: "rel2", context: UpdateTrust.context
        )
        try v3Manifest.write(to: manifestURL)
        let upToDate = try await coordinator.checkForUpdate(feed: feed, installedSequence: 3, os: Self.ios17, now: Self.now)
        XCTAssertEqual(upToDate.status, .upToDate(installedSequence: 3))
        let persisted = try await store.state(appIdentifier: Self.sentinelID, channel: "sentinel-fixture")
        XCTAssertEqual(persisted.acceptedKeys?.epoch, 2)
    }

    // MARK: - 3. Corrupted Artifact, Symlink, Redirect & PR #61 Envelope Format

    func testCorruptedArtifactCleanupAndGitHubRedirectPolicy() async throws {
        let dir = try makeTempDir()
        let owner = Curve25519.Signing.PrivateKey()
        let publisher = Curve25519.Signing.PrivateKey()
        let root = UpdateRoot(keys: ["root1": owner.publicKey.rawRepresentation])

        let expected = Data("good-bytes".utf8)
        var corrupt = expected
        corrupt[0] ^= 0xFF

        let keysURL = dir.appendingPathComponent("keys.json")
        let manifestURL = dir.appendingPathComponent("manifest.json")
        let badURL = dir.appendingPathComponent("bad.ipa")
        let stateURL = dir.appendingPathComponent("state.json")
        let stagingDir = dir.appendingPathComponent("staging", isDirectory: true)

        try makeKeyList(owner: owner, keys: [("rel1", publisher, ["sentinel-fixture"], -60, 3600)]).write(to: keysURL)
        try makeSignedFile(payload: try makeManifest(artifactBytes: expected), key: publisher, id: "rel1", context: UpdateTrust.context).write(to: manifestURL)
        try corrupt.write(to: badURL)

        let feed = ReleaseFeedConfig(
            appIdentifier: Self.sentinelID, channel: "sentinel-fixture",
            keyListRef: .localFile(keysURL), manifestRef: .localFile(manifestURL), artifactRef: .localFile(badURL)
        )
        let coordinator = UpdateCoordinator(root: root, transport: LocalFixtureTransport(), stateStore: UpdateStateStore(fileURL: stateURL))
        let check = try await coordinator.checkForUpdate(feed: feed, installedSequence: 1, os: Self.ios17, now: Self.now)
        guard case .updateAvailable(let v2) = check.status else { return XCTFail("Expected updateAvailable") }

        do {
            _ = try await coordinator.downloadAndVerify(feed: feed, release: v2, stagingDirectory: stagingDir, os: Self.ios17, now: Self.now)
            XCTFail("Expected artifactWrongHash")
        } catch let err as UpdateReleaseError {
            XCTAssertEqual(err, .artifactWrongHash)
        }
        let leftover = (try? FileManager.default.contentsOfDirectory(atPath: stagingDir.path)) ?? []
        XCTAssertTrue(leftover.isEmpty, "Failed download must delete staged file")

        // Symlink refusal.
        let linkURL = dir.appendingPathComponent("link.ipa")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: badURL)
        XCTAssertThrowsError(try UpdateArtifactVerifier.verifyFile(
            at: linkURL,
            expected: PackageDigest(size: expected.count, sha256: updateHex(SHA256.hash(data: expected)))
        ))

        // PR #61 envelope format interoperability check (sorted JSON + base64 payload & Ed25519 signature).
        let pr61Payload = try JSONSerialization.data(withJSONObject: [
            "appIdentifier": Self.sentinelID,
            "artifact": ["sha256": updateHex(SHA256.hash(data: expected)), "size": expected.count],
            "build": "11",
            "bundles": [["identifier": Self.sentinelID, "path": "", "required": true]],
            "channel": "sentinel-fixture",
            "expiresAt": Self.now.addingTimeInterval(3600).timeIntervalSinceReferenceDate,
            "minimumOS": "16.0",
            "notes": ["PR #61 envelope interop check"],
            "schema": 1,
            "sequence": 2,
            "version": "1.1",
        ], options: .sortedKeys)
        let pr61Sig = try publisher.signature(for: UpdateTrust.context + pr61Payload)
        let pr61Envelope = try JSONSerialization.data(withJSONObject: [
            "keyID": "rel1",
            "payload": pr61Payload.base64EncodedString(),
            "signature": pr61Sig.base64EncodedString(),
        ], options: .sortedKeys)
        let keys = try root.verify(try Data(contentsOf: keysURL), accepted: nil, now: Self.now)
        let trust = UpdateTrust(publishers: keys, channel: "sentinel-fixture", appIdentifier: Self.sentinelID)
        XCTAssertEqual(try trust.verify(pr61Envelope, accepted: nil, os: Self.ios17, now: Self.now).manifest.notes, ["PR #61 envelope interop check"])

        // GitHub URL & redirect sanitization policy.
        let goodURL = try GitHubReleaseTransport.releaseAssetURL(
            owner: "perezreynaldo1226-afk", repository: "continuum", tag: "sentinel-1.1", assetName: "sentinel-1.1.ipa"
        )
        var redirReq = URLRequest(url: URL(string: "https://release-assets.githubusercontent.com/pkg")!)
        redirReq.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        redirReq.setValue("sid=abc", forHTTPHeaderField: "Cookie")
        let sanitized = GitHubReleaseTransport.sanitizeRedirect(redirReq)
        XCTAssertNotNil(sanitized)
        XCTAssertNil(sanitized?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(sanitized?.value(forHTTPHeaderField: "Cookie"))

        XCTAssertNil(GitHubReleaseTransport.sanitizeRedirect(URLRequest(url: URL(string: "https://evil.example/pkg")!)))
        XCTAssertNil(GitHubReleaseTransport.sanitizeRedirect(URLRequest(url: URL(string: "http://github.com/a/b")!)))
        XCTAssertEqual(goodURL.host, "github.com")
        XCTAssertThrowsError(try GitHubReleaseTransport.validateURL(URL(string: "https://user:pass@github.com/a/b")!))
        XCTAssertThrowsError(try GitHubReleaseTransport.releaseAssetURL(owner: "a", repository: "b", tag: "../escape", assetName: "x.ipa"))
    }

    func testGitHubReleasesIndexParsesAssetsAndRejectsUnsafeURLs() throws {
        let apiURL = try GitHubReleasesIndex.latestReleaseAPIURL(owner: "perezreynaldo1226-afk", repository: "continuum")
        XCTAssertEqual(apiURL.absoluteString, "https://api.github.com/repos/perezreynaldo1226-afk/continuum/releases/latest")
        XCTAssertThrowsError(try GitHubReleasesIndex.latestReleaseAPIURL(owner: "../evil", repository: "continuum"))
        XCTAssertThrowsError(try GitHubReleasesIndex.latestReleaseAPIURL(owner: "a%2Fb", repository: "continuum"))
        XCTAssertThrowsError(try GitHubReleasesIndex.latestReleaseAPIURL(owner: "a\\b", repository: "continuum"))

        let goodJSON = """
        {
          "tag_name": "sentinel-1.1",
          "assets": [
            {"name": "keys.json", "browser_download_url": "https://github.com/perezreynaldo1226-afk/continuum/releases/download/sentinel-1.1/keys.json"},
            {"name": "manifest.json", "browser_download_url": "https://github.com/perezreynaldo1226-afk/continuum/releases/download/sentinel-1.1/manifest.json"},
            {"name": "sentinel-1.1.ipa", "browser_download_url": "https://objects.githubusercontent.com/sentinel-1.1.ipa"}
          ]
        }
        """.data(using: .utf8)!
        let resolved = try GitHubReleasesIndex.parseRelease(
            data: goodJSON,
            appIdentifier: Self.sentinelID,
            channel: "sentinel-fixture"
        )
        XCTAssertEqual(resolved.tagName, "sentinel-1.1")
        XCTAssertNotNil(resolved.feedPointer)

        var index = try XCTUnwrap(JSONSerialization.jsonObject(with: goodJSON) as? [String: Any])
        let assets = try XCTUnwrap(index["assets"] as? [[String: String]])
        index["assets"] = assets + [assets[0]]
        XCTAssertThrowsError(try GitHubReleasesIndex.parseRelease(
            data: JSONSerialization.data(withJSONObject: index),
            appIdentifier: Self.sentinelID, channel: "sentinel-fixture"
        ))
        index["assets"] = assets + [["name": "another.ipa", "browser_download_url": "https://objects.githubusercontent.com/another.ipa"]]
        XCTAssertThrowsError(try GitHubReleasesIndex.parseRelease(
            data: JSONSerialization.data(withJSONObject: index),
            appIdentifier: Self.sentinelID, channel: "sentinel-fixture"
        ))

        let badJSON = """
        {
          "tag_name": "sentinel-1.1",
          "assets": [
            {"name": "keys.json", "browser_download_url": "https://evil.example.com/keys.json"}
          ]
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try GitHubReleasesIndex.parseRelease(
            data: badJSON,
            appIdentifier: Self.sentinelID,
            channel: "sentinel-fixture"
        ))
    }

    @MainActor
    func testUpdateViewModelCheckDownloadAndReadyFlow() async throws {
        let dir = try makeTempDir()
        let stagingDir = dir.appendingPathComponent("staging", isDirectory: true)
        let stateURL = dir.appendingPathComponent("state.json")
        let rootPriv = Curve25519.Signing.PrivateKey()
        let pubPriv = Curve25519.Signing.PrivateKey()
        let root = UpdateRoot(keys: ["r1": rootPriv.publicKey.rawRepresentation])

        let artifactData = Data(repeating: 0x5A, count: 96 * 1024)
        let artifactURL = dir.appendingPathComponent("sentinel-1.1.ipa")
        try artifactData.write(to: artifactURL)

        let keysURL = dir.appendingPathComponent("keys.json")
        let keyListData = try makeKeyList(
            owner: rootPriv,
            rootID: "r1",
            keys: [("p1", pubPriv, ["sentinel-fixture"], -60, 3600)],
            epoch: 1,
            releaseFloor: 0
        )
        try keyListData.write(to: keysURL)

        let manifestURL = dir.appendingPathComponent("manifest.json")
        let manifestPayload = try makeManifest(
            appIdentifier: Self.sentinelID,
            channel: "sentinel-fixture",
            sequence: 2,
            version: "1.1",
            artifactBytes: artifactData,
            notes: ["Authenticated Sentinel 1.1 note"]
        )
        let signedManifest = try makeSignedFile(
            payload: manifestPayload,
            key: pubPriv,
            id: "p1",
            context: UpdateTrust.context
        )
        try signedManifest.write(to: manifestURL)
        let pointerURL = dir.appendingPathComponent("channel.json")
        try JSONEncoder().encode(ChannelFeedPointer(
            appIdentifier: Self.sentinelID, channel: "sentinel-fixture",
            keyListRef: .localFile(keysURL), manifestRef: .localFile(manifestURL), artifactRef: .localFile(artifactURL)
        )).write(to: pointerURL)

        let coordinator = UpdateCoordinator(
            root: root,
            transport: LocalFixtureTransport(),
            stateStore: UpdateStateStore(fileURL: stateURL)
        )
        var readyCandidate: VerifiedUpdateCandidate?
        let vm = UpdateViewModel(coordinator: coordinator) { candidate in
            readyCandidate = candidate
        }

        await vm.checkForUpdates(
            pointerRef: .localFile(pointerURL),
            appIdentifier: Self.sentinelID,
            channel: "sentinel-fixture",
            installedSequence: 1,
            os: Self.ios17,
            now: Self.now
        )
        guard case .available(let release) = vm.state else {
            return XCTFail("Expected .available state, got \(vm.state)")
        }
        XCTAssertEqual(release.manifest.notes, ["Authenticated Sentinel 1.1 note"])

        await vm.downloadAndVerify(stagingDirectory: stagingDir, os: Self.ios17, now: Self.now)
        guard case .readyToInstall(let candidate) = vm.state else {
            return XCTFail("Expected .readyToInstall state, got \(vm.state)")
        }
        XCTAssertEqual(candidate.release.manifest.version, "1.1")
        XCTAssertEqual(readyCandidate?.artifact, candidate.artifact)

        // The host may already be using this verified candidate. Reset must
        // leave its file intact until ownership-aware cleanup is implemented.
        vm.reset()
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidate.stagedArtifactURL.path))
        XCTAssertEqual(vm.state, .idle)
    }

    @MainActor
    func testViewModelChecksGitHubReleaseIndexEndToEnd() async throws {
        let dir = try makeTempDir()
        let stateURL = dir.appendingPathComponent("state.json")
        let rootPriv = Curve25519.Signing.PrivateKey()
        let pubPriv = Curve25519.Signing.PrivateKey()
        let root = UpdateRoot(keys: ["r1": rootPriv.publicKey.rawRepresentation])

        let artifactData = Data(repeating: 0x3C, count: 64 * 1024)
        let keyListData = try makeKeyList(
            owner: rootPriv,
            rootID: "r1",
            keys: [("p1", pubPriv, ["sentinel-release"], -60, 3600)],
            epoch: 1,
            releaseFloor: 0
        )
        let manifestPayload = try makeManifest(
            appIdentifier: Self.sentinelID,
            channel: "sentinel-release",
            sequence: 3,
            version: "1.2",
            artifactBytes: artifactData,
            notes: ["GitHub release 1.2"]
        )
        let signedManifest = try makeSignedFile(
            payload: manifestPayload,
            key: pubPriv,
            id: "p1",
            context: UpdateTrust.context
        )

        let latestURL = "https://api.github.com/repos/continuum/sentinel/releases/latest"
        let keysURL = "https://github.com/continuum/sentinel/releases/download/v1.2/keys.json"
        let manifestURL = "https://github.com/continuum/sentinel/releases/download/v1.2/manifest.json"
        let artifactURL = "https://github.com/continuum/sentinel/releases/download/v1.2/sentinel-1.2.ipa"
        let releaseJSON = """
        {
          "tag_name": "v1.2",
          "assets": [
            { "name": "keys.json", "browser_download_url": "\(keysURL)" },
            { "name": "manifest.json", "browser_download_url": "\(manifestURL)" },
            { "name": "sentinel-1.2.ipa", "browser_download_url": "\(artifactURL)" }
          ]
        }
        """.data(using: .utf8)!

        struct MockGitHubTransport: ReleaseTransport {
            let responses: [String: Data]
            func fetchMetadata(_ source: ReleaseResourceRef, maxBytes: Int) async throws -> Data {
                guard case .remoteHTTPS(let url) = source,
                      let data = responses[url.absoluteString] else {
                    throw ReleaseTransportError.httpStatus(404)
                }
                guard data.count <= maxBytes else { throw ReleaseTransportError.responseTooLarge }
                return data
            }
            func downloadArtifact(
                _ source: ReleaseResourceRef,
                to destination: URL,
                expectedSize: Int,
                onProgress: (@Sendable (Int64, Int64?) -> Void)?
            ) async throws {
                throw ReleaseTransportError.httpStatus(501)
            }
        }

        let coordinator = UpdateCoordinator(
            root: root,
            transport: MockGitHubTransport(responses: [
                latestURL: releaseJSON,
                keysURL: keyListData,
                manifestURL: signedManifest,
            ]),
            stateStore: UpdateStateStore(fileURL: stateURL)
        )
        let vm = UpdateViewModel(coordinator: coordinator)
        await vm.checkGitHubRelease(
            owner: "continuum",
            repository: "sentinel",
            appIdentifier: Self.sentinelID,
            channel: "sentinel-release",
            installedSequence: 2,
            os: Self.ios17,
            now: Self.now
        )
        guard case .available(let release) = vm.state else {
            return XCTFail("Expected .available state, got \(vm.state)")
        }
        XCTAssertEqual(release.manifest.version, "1.2")
        XCTAssertEqual(release.manifest.sequence, 3)
        XCTAssertEqual(vm.feed?.artifactRef, .remoteHTTPS(URL(string: artifactURL)!))
        XCTAssertFalse(RenewalEngine.capabilities.isEmpty)
        XCTAssertTrue(RenewalEngine.capabilities.allSatisfy { $0.engine == .renewal })
    }
}
