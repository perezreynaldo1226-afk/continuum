import ContinuumCore
import CryptoKit
import Foundation
import XCTest
@testable import RenewalEngine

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

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("continuum-update-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - 1. End-to-End Sentinel 1.0 -> 1.1 Discovery, Verification, Download & Handoff

    func testSentinel10To11DiscoveryAndVerifiedDownload() async throws {
        let dir = try makeTempDir()
        let owner = Curve25519.Signing.PrivateKey()
        let publisher = Curve25519.Signing.PrivateKey()
        let root = UpdateRoot(keys: ["root1": owner.publicKey.rawRepresentation])

        let artifactBytes = Data("sentinel-1.1-fixture-payload".utf8)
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
        let stagingDir = dir.appendingPathComponent("staging", isDirectory: true)
        try keyListData.write(to: keysURL)
        try signedManifest.write(to: manifestURL)
        try artifactBytes.write(to: artifactURL)

        let feed = ReleaseFeedConfig(
            appIdentifier: Self.sentinelID,
            channel: "sentinel-fixture",
            keyListRef: .localFile(keysURL),
            manifestRef: .localFile(manifestURL),
            artifactRef: .localFile(artifactURL)
        )
        let coordinator = UpdateCoordinator(root: root, transport: LocalFixtureTransport())

        // Sentinel 1.0 (sequence 1) discovers Sentinel 1.1 (sequence 2).
        let check = try await coordinator.checkForUpdate(
            feed: feed,
            installedSequence: 1,
            os: Self.ios17,
            now: Self.now
        )
        guard case .updateAvailable(let verified) = check.status else {
            return XCTFail("Expected updateAvailable, got \(check.status)")
        }
        XCTAssertEqual(verified.manifest.version, "1.1")
        XCTAssertEqual(verified.manifest.sequence, 2)
        XCTAssertEqual(verified.manifest.notes, ["Sentinel 1.1 fixture release", "Preserves local data token check"])
        XCTAssertEqual(verified.asCoreReleaseManifest.version, "1.1")
        XCTAssertEqual(verified.asCoreReleaseManifest.sequence, 2)

        // Download and verify into private staging.
        let candidate = try await coordinator.downloadAndVerify(
            release: verified,
            acceptedKeys: check.acceptedKeys,
            artifactRef: check.artifactRef,
            stagingDirectory: stagingDir,
            os: Self.ios17,
            now: Self.now
        )
        XCTAssertEqual(candidate.appIdentifier, Self.sentinelID)
        XCTAssertEqual(candidate.artifact.size, artifactBytes.count)
        XCTAssertEqual(candidate.artifact.sha256, updateHex(SHA256.hash(data: artifactBytes)))
        XCTAssertEqual(candidate.coreManifest.notes, verified.manifest.notes)
        XCTAssertEqual(try Data(contentsOf: candidate.stagedArtifactURL), artifactBytes)

        // When Sentinel 1.1 (sequence 2) is already installed, report upToDate.
        let upToDate = try await coordinator.checkForUpdate(
            feed: feed,
            installedSequence: 2,
            acceptedKeys: candidate.acceptedKeys,
            acceptedRelease: candidate.acceptedRelease,
            os: Self.ios17,
            now: Self.now
        )
        XCTAssertEqual(upToDate.status, .upToDate(installedSequence: 2))
    }

    // MARK: - 2. Rejection of Tampered Artifacts, Metadata, Symlinks & Rollbacks

    func testRejectsCorruptedArtifactAndRemovesStagedFile() async throws {
        let dir = try makeTempDir()
        let owner = Curve25519.Signing.PrivateKey()
        let publisher = Curve25519.Signing.PrivateKey()
        let root = UpdateRoot(keys: ["root1": owner.publicKey.rawRepresentation])

        let expectedBytes = Data("good-sentinel-bytes!".utf8)
        var corruptedBytes = expectedBytes
        corruptedBytes[0] ^= 0xFF

        let keysURL = dir.appendingPathComponent("keys.json")
        let manifestURL = dir.appendingPathComponent("manifest.json")
        let badArtifactURL = dir.appendingPathComponent("bad.ipa")
        let stagingDir = dir.appendingPathComponent("staging", isDirectory: true)

        try makeKeyList(owner: owner, keys: [("rel1", publisher, ["sentinel-fixture"], -60, 3600)]).write(to: keysURL)
        let manifestPayload = try makeManifest(artifactBytes: expectedBytes)
        try makeSignedFile(payload: manifestPayload, key: publisher, id: "rel1", context: UpdateTrust.context).write(to: manifestURL)
        try corruptedBytes.write(to: badArtifactURL)

        let feed = ReleaseFeedConfig(
            appIdentifier: Self.sentinelID,
            channel: "sentinel-fixture",
            keyListRef: .localFile(keysURL),
            manifestRef: .localFile(manifestURL),
            artifactRef: .localFile(badArtifactURL)
        )
        let coordinator = UpdateCoordinator(root: root, transport: LocalFixtureTransport())
        let check = try await coordinator.checkForUpdate(feed: feed, installedSequence: 1, os: Self.ios17, now: Self.now)
        guard case .updateAvailable(let verified) = check.status else {
            return XCTFail("Expected updateAvailable")
        }

        do {
            _ = try await coordinator.downloadAndVerify(
                release: verified,
                acceptedKeys: check.acceptedKeys,
                artifactRef: check.artifactRef,
                stagingDirectory: stagingDir,
                os: Self.ios17,
                now: Self.now
            )
            XCTFail("Expected artifactWrongHash")
        } catch let error as UpdateReleaseError {
            XCTAssertEqual(error, .artifactWrongHash)
        }
        let leftover = (try? FileManager.default.contentsOfDirectory(atPath: stagingDir.path)) ?? []
        XCTAssertTrue(leftover.isEmpty, "Failed download must not leave staged artifact behind")
    }

    func testRejectsSymlinkArtifactAndRollbackAndTamperedNotes() async throws {
        let dir = try makeTempDir()
        let owner = Curve25519.Signing.PrivateKey()
        let publisher = Curve25519.Signing.PrivateKey()
        let root = UpdateRoot(keys: ["root1": owner.publicKey.rawRepresentation])

        let artifact = Data("real-artifact".utf8)
        let realURL = dir.appendingPathComponent("real.ipa")
        let linkURL = dir.appendingPathComponent("link.ipa")
        try artifact.write(to: realURL)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: realURL)

        XCTAssertThrowsError(try UpdateArtifactVerifier.verifyFile(
            at: linkURL,
            expected: PackageDigest(size: artifact.count, sha256: updateHex(SHA256.hash(data: artifact)))
        )) { err in
            XCTAssertEqual(err as? UpdateReleaseError, .artifactUnreadable)
        }

        let keyListBytes = try makeKeyList(owner: owner, keys: [("rel1", publisher, ["sentinel-fixture"], -60, 3600)])
        let keys = try root.verify(keyListBytes, accepted: nil, now: Self.now)
        let manifestPayload = try makeManifest(sequence: 3, artifactBytes: artifact)
        let signed = try makeSignedFile(payload: manifestPayload, key: publisher, id: "rel1", context: UpdateTrust.context)

        // Tamper signature / notes byte.
        var tamperedEnvelope = try JSONDecoder().decode(SignedFile.self, from: signed)
        var tamperedText = String(data: tamperedEnvelope.payload, encoding: .utf8)!
        tamperedText = tamperedText.replacingOccurrences(of: "Sentinel 1.1", with: "Sentinel 9.9")
        tamperedEnvelope = SignedFile(keyID: tamperedEnvelope.keyID, payload: Data(tamperedText.utf8), signature: tamperedEnvelope.signature)
        let tamperedBytes = try JSONEncoder().encode(tamperedEnvelope)

        let trust = UpdateTrust(publishers: keys, channel: "sentinel-fixture", appIdentifier: Self.sentinelID)
        XCTAssertThrowsError(try trust.verify(tamperedBytes, accepted: nil, os: Self.ios17, now: Self.now)) { err in
            XCTAssertEqual(err as? UpdateReleaseError, .badSignature)
        }

        // Reject domain-context swap (key-list signature presented as manifest).
        XCTAssertThrowsError(try trust.verify(keyListBytes, accepted: nil, os: Self.ios17, now: Self.now)) { err in
            XCTAssertEqual(err as? UpdateReleaseError, .unknownKey)
        }

        // Reject rollback below accepted sequence, same-sequence digest conflict, wrong app, wrong channel, old OS.
        let v3 = try trust.verify(signed, accepted: nil, os: Self.ios17, now: Self.now)
        let v2Payload = try makeManifest(sequence: 2, version: "1.0", build: "10", artifactBytes: artifact)
        let v2Signed = try makeSignedFile(payload: v2Payload, key: publisher, id: "rel1", context: UpdateTrust.context)
        XCTAssertThrowsError(try trust.verify(v2Signed, accepted: v3.accepted, os: Self.ios17, now: Self.now)) { err in
            XCTAssertEqual(err as? UpdateReleaseError, .rollback)
        }

        let v3Conflict = try makeManifest(sequence: 3, version: "1.1", build: "12", artifactBytes: artifact)
        let v3ConflictSigned = try makeSignedFile(payload: v3Conflict, key: publisher, id: "rel1", context: UpdateTrust.context)
        XCTAssertThrowsError(try trust.verify(v3ConflictSigned, accepted: v3.accepted, os: Self.ios17, now: Self.now)) { err in
            XCTAssertEqual(err as? UpdateReleaseError, .conflictingRelease)
        }

        let wrongAppTrust = UpdateTrust(publishers: keys, channel: "sentinel-fixture", appIdentifier: "com.continuum.other")
        XCTAssertThrowsError(try wrongAppTrust.verify(signed, accepted: nil, os: Self.ios17, now: Self.now)) { err in
            XCTAssertEqual(err as? UpdateReleaseError, .wrongApp)
        }

        let wrongChannelTrust = UpdateTrust(publishers: keys, channel: "beta", appIdentifier: Self.sentinelID)
        XCTAssertThrowsError(try wrongChannelTrust.verify(signed, accepted: nil, os: Self.ios17, now: Self.now)) { err in
            XCTAssertEqual(err as? UpdateReleaseError, .keyNotValid)
        }

        XCTAssertThrowsError(try trust.verify(signed, accepted: nil, os: Self.ios15, now: Self.now)) { err in
            XCTAssertEqual(err as? UpdateReleaseError, .unsupportedOS)
        }
    }

    // MARK: - 3. Key Rotation, Revocation, Expiry & Release Floor (PR #61 parity)

    func testKeyRotationExpiryAndReleaseFloor() throws {
        let owner = Curve25519.Signing.PrivateKey()
        let rel1 = Curve25519.Signing.PrivateKey()
        let rel2 = Curve25519.Signing.PrivateKey()
        let root = UpdateRoot(keys: ["root1": owner.publicKey.rawRepresentation])

        // Root key cannot also serve as a release key.
        let badList = try makeKeyList(owner: owner, keys: [("oops", owner, ["beta"], -60, 3600)])
        XCTAssertThrowsError(try root.verify(badList, accepted: nil, now: Self.now)) { err in
            XCTAssertEqual(err as? UpdateReleaseError, .invalid("root used as a release key"))
        }

        let epoch1 = try root.verify(
            try makeKeyList(owner: owner, keys: [("rel1", rel1, ["beta"], -60, 3600)], epoch: 1, releaseFloor: 0),
            accepted: nil,
            now: Self.now
        )
        let epoch2 = try root.verify(
            try makeKeyList(owner: owner, keys: [("rel2", rel2, ["beta"], -60, 3600)], epoch: 2, releaseFloor: 6),
            accepted: epoch1.accepted,
            now: Self.now
        )

        // Epoch rollback refused.
        XCTAssertThrowsError(try root.verify(epoch1.accepted.file, accepted: epoch2.accepted, now: Self.now)) { err in
            XCTAssertEqual(err as? UpdateReleaseError, .rollback)
        }

        let artifact = Data("pkg".utf8)
        let trust2 = UpdateTrust(publishers: epoch2, channel: "beta", appIdentifier: Self.sentinelID)
        let oldKeySigned = try makeSignedFile(
            payload: try makeManifest(channel: "beta", sequence: 6, artifactBytes: artifact),
            key: rel1,
            id: "rel1",
            context: UpdateTrust.context
        )
        XCTAssertThrowsError(try trust2.verify(oldKeySigned, accepted: nil, os: Self.ios17, now: Self.now)) { err in
            XCTAssertEqual(err as? UpdateReleaseError, .unknownKey)
        }

        let belowFloorSigned = try makeSignedFile(
            payload: try makeManifest(channel: "beta", sequence: 5, artifactBytes: artifact),
            key: rel2,
            id: "rel2",
            context: UpdateTrust.context
        )
        XCTAssertThrowsError(try trust2.verify(belowFloorSigned, accepted: nil, os: Self.ios17, now: Self.now)) { err in
            XCTAssertEqual(err as? UpdateReleaseError, .rollback)
        }

        let validAtFloor = try makeSignedFile(
            payload: try makeManifest(channel: "beta", sequence: 6, artifactBytes: artifact),
            key: rel2,
            id: "rel2",
            context: UpdateTrust.context
        )
        XCTAssertEqual(try trust2.verify(validAtFloor, accepted: nil, os: Self.ios17, now: Self.now).manifest.sequence, 6)

        // Expired manifest rejected.
        let expired = try makeSignedFile(
            payload: try makeManifest(channel: "beta", sequence: 7, expiresOffset: -1, artifactBytes: artifact),
            key: rel2,
            id: "rel2",
            context: UpdateTrust.context
        )
        XCTAssertThrowsError(try trust2.verify(expired, accepted: nil, os: Self.ios17, now: Self.now)) { err in
            XCTAssertEqual(err as? UpdateReleaseError, .expired)
        }
    }

    // MARK: - 4. Scoped GitHub Release Transport Policy (Offline Validation Only)

    func testGitHubTransportRejectsUnsafeURLsAndBuildsScopedAssetURL() throws {
        let valid = try GitHubReleaseTransport.releaseAssetURL(
            owner: "perezreynaldo1226-afk",
            repository: "continuum",
            tag: "sentinel-1.1",
            assetName: "sentinel-1.1.ipa"
        )
        XCTAssertEqual(valid.absoluteString, "https://github.com/perezreynaldo1226-afk/continuum/releases/download/sentinel-1.1/sentinel-1.1.ipa")

        XCTAssertThrowsError(try GitHubReleaseTransport.validateURL(URL(string: "http://github.com/a/b")!)) { err in
            XCTAssertEqual(err as? ReleaseTransportError, .insecureScheme)
        }
        XCTAssertThrowsError(try GitHubReleaseTransport.validateURL(URL(string: "https://evil.example/a/b")!)) { err in
            XCTAssertEqual(err as? ReleaseTransportError, .disallowedHost("evil.example"))
        }
        XCTAssertThrowsError(try GitHubReleaseTransport.validateURL(URL(string: "https://user:pass@github.com/a/b")!)) { err in
            XCTAssertEqual(err as? ReleaseTransportError, .invalidResource)
        }
        XCTAssertThrowsError(try GitHubReleaseTransport.releaseAssetURL(owner: "a", repository: "b", tag: "../escape", assetName: "x.ipa")) { err in
            XCTAssertEqual(err as? ReleaseTransportError, .invalidResource)
        }
    }
}
