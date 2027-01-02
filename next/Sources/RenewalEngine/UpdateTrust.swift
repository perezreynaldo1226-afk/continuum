// Reused and generalized from Continuum's own `qualification/phase4/UpdateKeys.swift`
// and `qualification/phase4/UpdateRelease.swift` at commit e4ab74ea83f70a7400736eb29a69bb9c71d4f0ee.
//
// Compatibility note:
//   - Envelope-compatible with PR #61 (`release_tool.py`): `SignedFile` JSON
//     (`{"keyID", "payload", "signature"}`), Ed25519 via CryptoKit, `context + payload`
//     signing, and Foundation `deferredToDate` timestamps.
//   - Extended manifest payload schema for Continuum Next: replaces legacy five-role
//     Continuum host/`LiveProcess` assumptions with generic `ReleaseBundlePart`, adds
//     `appIdentifier` and authenticated `notes: [String]`, and reuses `ContinuumCore.PackageDigest`.
//   - Archive/ZIP inspection stays in `ContainerEngine` (no duplicate ZIP reader here).

import ContinuumCore
import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Errors

public enum UpdateReleaseError: Error, Equatable, Sendable {
    case busy
    case tooLarge
    case malformed
    case unknownKey
    case badSignature
    case unsupportedSchema
    case invalid(String)
    case wrongApp
    case wrongChannel
    case expired
    case rollback
    case conflictingRelease
    case unsupportedOS
    case keysExpired
    case keyNotValid
    case artifactUnreadable
    case artifactNotRegularFile
    case artifactWrongSize
    case artifactWrongHash
    case packageMismatch(String)
}

// MARK: - Signed Envelope (UpdateKeys.swift @ e4ab74e)

/// A signed JSON envelope: exact signed bytes, signer key ID, and Ed25519 signature.
public struct SignedFile: Codable, Equatable, Sendable {
    public let keyID: String
    public let payload: Data
    public let signature: Data

    public init(keyID: String, payload: Data, signature: Data) {
        self.keyID = keyID
        self.payload = payload
        self.signature = signature
    }

    /// Opens and verifies the envelope before inspecting any payload field.
    /// `context` separates signature domains (key list vs release manifest).
    public static func open(
        _ data: Data,
        maxBytes: Int,
        context: Data,
        key: (String) throws -> Data?
    ) throws -> Data {
        guard data.count <= maxBytes else { throw UpdateReleaseError.tooLarge }
        guard let file = try? JSONDecoder().decode(SignedFile.self, from: data) else {
            throw UpdateReleaseError.malformed
        }
        guard let raw = try key(file.keyID),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
            throw UpdateReleaseError.unknownKey
        }
        guard publicKey.isValidSignature(file.signature, for: context + file.payload) else {
            throw UpdateReleaseError.badSignature
        }
        struct Version: Codable { let schema: Int }
        guard let version = try? JSONDecoder().decode(Version.self, from: file.payload) else {
            throw UpdateReleaseError.malformed
        }
        guard version.schema == 1 else { throw UpdateReleaseError.unsupportedSchema }
        return file.payload
    }
}

/// The newest root-authenticated publisher key list accepted by this installation.
public struct AcceptedKeys: Codable, Equatable, Sendable {
    public let epoch: Int
    public let digest: String
    public let publishers: Set<String>
    public let releaseFloor: Int
    /// Exact signed list bytes so it can be re-verified before every later step.
    public let file: Data

    public init(epoch: Int, digest: String, publishers: Set<String>, releaseFloor: Int, file: Data) {
        self.epoch = epoch
        self.digest = digest
        self.publishers = publishers
        self.releaseFloor = releaseFloor
        self.file = file
    }

    public func follow(_ earlier: AcceptedKeys?) throws {
        guard let earlier else { return }
        guard epoch >= earlier.epoch else { throw UpdateReleaseError.rollback }
        guard epoch > earlier.epoch || digest == earlier.digest else {
            throw UpdateReleaseError.conflictingRelease
        }
    }
}

public struct PublisherKeys: Equatable, Sendable {
    public struct Key: Codable, Equatable, Sendable {
        public let id: String
        public let publicKey: Data
        public let channels: Set<String>
        public let validFrom: Date
        public let validUntil: Date

        public init(id: String, publicKey: Data, channels: Set<String>, validFrom: Date, validUntil: Date) {
            self.id = id
            self.publicKey = publicKey
            self.channels = channels
            self.validFrom = validFrom
            self.validUntil = validUntil
        }

        public var fingerprint: String { updateHex(SHA256.hash(data: publicKey)) }
    }

    public let accepted: AcceptedKeys
    public let expiresAt: Date
    private let keys: [Key]
    public var epoch: Int { accepted.epoch }

    fileprivate init(accepted: AcceptedKeys, expiresAt: Date, keys: [Key]) {
        self.accepted = accepted
        self.expiresAt = expiresAt
        self.keys = keys
    }

    public func key(_ id: String, channel: String, now: Date) throws -> Key? {
        guard expiresAt > now else { throw UpdateReleaseError.keysExpired }
        guard let key = keys.first(where: { $0.id == id }) else { return nil }
        guard key.channels.contains(channel), key.validFrom <= now, now < key.validUntil else {
            throw UpdateReleaseError.keyNotValid
        }
        return key
    }
}

/// Pinned public root keys embedded in the host app. Nothing from a feed or package
/// can add to this trust anchor. Separate from Apple code-signing certificates.
public struct UpdateRoot: Sendable {
    public static let maxBytes = 32 * 1024
    public static let maxKeys = 8
    public static let context = Data("Continuum publisher keys v1\n".utf8)

    public let keys: [String: Data]

    public init(keys: [String: Data]) {
        self.keys = keys
    }

    private struct List: Codable {
        let schema: Int
        let epoch: Int
        let expiresAt: Date
        let releaseFloor: Int
        let keys: [PublisherKeys.Key]
    }

    public func verify(_ data: Data, accepted: AcceptedKeys?, now: Date) throws -> PublisherKeys {
        let payload = try SignedFile.open(data, maxBytes: Self.maxBytes, context: Self.context) { keys[$0] }
        guard let list = try? JSONDecoder().decode(List.self, from: payload) else {
            throw UpdateReleaseError.malformed
        }
        func require(_ condition: Bool, _ what: String) throws {
            guard condition else { throw UpdateReleaseError.invalid(what) }
        }
        try require(list.epoch > 0 && list.releaseFloor >= 0, "epoch")
        try require(list.keys.count <= Self.maxKeys, "too many keys")
        try require(Set(list.keys.map(\.id)).count == list.keys.count, "repeated key name")
        try require(Set(list.keys.map(\.publicKey)).count == list.keys.count, "repeated key")
        for key in list.keys {
            try require(key.publicKey.count == 32 && !key.id.isEmpty && !key.channels.isEmpty, "key")
            try require(key.validFrom.timeIntervalSinceReferenceDate.isFinite
                        && key.validUntil.timeIntervalSinceReferenceDate.isFinite
                        && key.validFrom < key.validUntil, "key dates")
            try require(!keys.values.contains(key.publicKey), "root used as a release key")
        }
        guard list.expiresAt.timeIntervalSinceReferenceDate.isFinite, list.expiresAt > now else {
            throw UpdateReleaseError.keysExpired
        }
        let result = AcceptedKeys(
            epoch: list.epoch,
            digest: updateHex(SHA256.hash(data: payload)),
            publishers: Set(list.keys.map(\.fingerprint)),
            releaseFloor: list.releaseFloor,
            file: data
        )
        try result.follow(accepted)
        return PublisherKeys(accepted: result, expiresAt: list.expiresAt, keys: list.keys)
    }
}

// MARK: - Generic Next Release Manifest (UpdateRelease.swift @ e4ab74e)

/// One bundle inside a released app (empty `path` for the host app, `PlugIns/*.appex` or
/// `Extensions/*.appex` for optional/required extensions). Replaces legacy five-role assumptions.
public struct ReleaseBundlePart: Codable, Equatable, Sendable {
    public let path: String
    public let identifier: String
    public let required: Bool?

    public init(path: String, identifier: String, required: Bool? = nil) {
        self.path = path
        self.identifier = identifier
        self.required = required
    }
}

/// Signed release record for any Continuum Next app or fixture (e.g., Sentinel 1.1 or Continuum).
public struct UpdateReleaseManifest: Codable, Equatable, Sendable {
    public let schema: Int
    public let appIdentifier: String
    public let channel: String
    /// Strictly monotonic release number used for anti-rollback and update ordering.
    public let sequence: Int
    public let version: String
    public let build: String
    public let minimumOS: String
    public let expiresAt: Date
    public let artifact: PackageDigest
    public let bundles: [ReleaseBundlePart]
    /// Authenticated release notes covered by the publisher signature.
    public let notes: [String]
    /// Optional provenance map of repository name to 40-char lowercase hex commit SHA.
    public let sources: [String: String]?

    public init(
        schema: Int = 1,
        appIdentifier: String,
        channel: String,
        sequence: Int,
        version: String,
        build: String,
        minimumOS: String,
        expiresAt: Date,
        artifact: PackageDigest,
        bundles: [ReleaseBundlePart],
        notes: [String],
        sources: [String: String]? = nil
    ) {
        self.schema = schema
        self.appIdentifier = appIdentifier
        self.channel = channel
        self.sequence = sequence
        self.version = version
        self.build = build
        self.minimumOS = minimumOS
        self.expiresAt = expiresAt
        self.artifact = artifact
        self.bundles = bundles
        self.notes = notes
        self.sources = sources
    }

    public var hostBundle: ReleaseBundlePart? { bundles.first { $0.path.isEmpty } }

    /// Bridges directly to `ContinuumCore.ReleaseManifest`.
    public var asCoreReleaseManifest: ReleaseManifest {
        ReleaseManifest(sequence: sequence, version: version, artifact: artifact, notes: notes)
    }
}

/// The newest release accepted for a specific app on this installation.
public struct AcceptedRelease: Codable, Equatable, Sendable {
    public let sequence: Int
    public let digest: String
    public let publisher: String

    public init(sequence: Int, digest: String, publisher: String) {
        self.sequence = sequence
        self.digest = digest
        self.publisher = publisher
    }
}

public struct VerifiedRelease: Equatable, Sendable {
    public let manifest: UpdateReleaseManifest
    public let digest: String
    public let publisher: String
    /// Exact signed manifest bytes so it can be re-verified before download or handoff.
    public let file: Data

    public var accepted: AcceptedRelease {
        AcceptedRelease(sequence: manifest.sequence, digest: digest, publisher: publisher)
    }

    public var asCoreReleaseManifest: ReleaseManifest {
        manifest.asCoreReleaseManifest
    }

    fileprivate init(manifest: UpdateReleaseManifest, digest: String, publisher: String, file: Data) {
        self.manifest = manifest
        self.digest = digest
        self.publisher = publisher
        self.file = file
    }
}

public struct UpdateTrust: Sendable {
    public static let maxBytes = 256 * 1024
    public static let maxArtifactBytes = 1024 * 1024 * 1024
    public static let maxNotesCount = 32
    public static let maxNoteUTF8Bytes = 512
    public static let context = Data("Continuum release manifest v1\n".utf8)

    public let publishers: PublisherKeys
    public let channel: String
    public let appIdentifier: String

    public init(publishers: PublisherKeys, channel: String, appIdentifier: String) {
        self.publishers = publishers
        self.channel = channel
        self.appIdentifier = appIdentifier
    }

    public func verify(
        _ data: Data,
        accepted: AcceptedRelease?,
        os: OperatingSystemVersion,
        now: Date
    ) throws -> VerifiedRelease {
        var publisher = ""
        let payload = try SignedFile.open(data, maxBytes: Self.maxBytes, context: Self.context) { keyID in
            let key = try publishers.key(keyID, channel: channel, now: now)
            publisher = key?.fingerprint ?? ""
            return key?.publicKey
        }
        guard let manifest = try? JSONDecoder().decode(UpdateReleaseManifest.self, from: payload) else {
            throw UpdateReleaseError.malformed
        }
        try Self.validate(manifest)

        guard manifest.appIdentifier.lowercased() == appIdentifier.lowercased() else {
            throw UpdateReleaseError.wrongApp
        }
        guard manifest.channel == channel else {
            throw UpdateReleaseError.wrongChannel
        }
        guard manifest.expiresAt.timeIntervalSinceReferenceDate.isFinite, manifest.expiresAt > now else {
            throw UpdateReleaseError.expired
        }
        guard manifest.sequence >= publishers.accepted.releaseFloor else {
            throw UpdateReleaseError.rollback
        }
        let digest = updateHex(SHA256.hash(data: payload))
        if let accepted {
            guard manifest.sequence >= accepted.sequence else { throw UpdateReleaseError.rollback }
            guard manifest.sequence > accepted.sequence || digest == accepted.digest else {
                throw UpdateReleaseError.conflictingRelease
            }
        }
        guard let needed = Self.parseOSVersion(manifest.minimumOS) else {
            throw UpdateReleaseError.invalid("minimum OS")
        }
        guard (os.majorVersion, os.minorVersion, os.patchVersion) >= needed else {
            throw UpdateReleaseError.unsupportedOS
        }
        return VerifiedRelease(manifest: manifest, digest: digest, publisher: publisher, file: data)
    }

    static func parseOSVersion(_ text: String) -> (Int, Int, Int)? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var values: [Int] = []
        values.reserveCapacity(3)
        for part in parts {
            guard (1...4).contains(part.utf8.count),
                  part.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = Int(part) else {
                return nil
            }
            values.append(number)
        }
        while values.count < 3 { values.append(0) }
        return (values[0], values[1], values[2])
    }

    private static func validate(_ manifest: UpdateReleaseManifest) throws {
        func require(_ condition: Bool, _ what: String) throws {
            guard condition else { throw UpdateReleaseError.invalid(what) }
        }
        func isHex(_ text: String, _ count: Int) -> Bool {
            text.utf8.count == count && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        func isChannelSlug(_ text: String) -> Bool {
            !text.isEmpty && text.utf8.count <= 64
                && text.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 || $0 == 95 }
        }
        func isSafeComponent(_ component: String) -> Bool {
            !component.isEmpty && component != "." && component != ".." && component.utf8.count <= 255
                && !component.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || $0 == "/" || $0 == "\\" || $0 == ":" }
        }

        try require(manifest.sequence > 0, "sequence")
        try require(isReleaseIdentifier(manifest.appIdentifier), "app identifier")
        try require(isChannelSlug(manifest.channel), "channel")
        try require(parseOSVersion(manifest.version) != nil && parseOSVersion(manifest.build) != nil, "version")
        try require(parseOSVersion(manifest.minimumOS) != nil, "minimum OS")
        try require((1...maxArtifactBytes).contains(manifest.artifact.size) && isHex(manifest.artifact.sha256, 64), "artifact")
        if let sources = manifest.sources {
            try require(!sources.isEmpty && sources.values.allSatisfy { isHex($0, 40) }, "sources")
        }

        try require(manifest.notes.count <= maxNotesCount, "too many notes")
        for note in manifest.notes {
            try require(!note.isEmpty && note.utf8.count <= maxNoteUTF8Bytes, "note length")
            try require(!note.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }, "note control character")
        }

        let bundles = manifest.bundles
        try require(!bundles.isEmpty, "bundles")
        try require(Set(bundles.map { $0.path.lowercased() }).count == bundles.count, "repeated path")
        try require(Set(bundles.map { $0.identifier.lowercased() }).count == bundles.count, "repeated identifier")
        let hosts = bundles.filter { $0.path.isEmpty }
        guard hosts.count == 1, let host = hosts.first else {
            throw UpdateReleaseError.invalid("host")
        }
        try require(host.identifier.lowercased() == manifest.appIdentifier.lowercased(), "host identifier mismatch")
        for bundle in bundles {
            try require(isReleaseIdentifier(bundle.identifier), "identifier")
            guard !bundle.path.isEmpty else { continue }
            try require(bundle.identifier.lowercased().hasPrefix(host.identifier.lowercased() + "."), "extension identifier")
            let parts = bundle.path.split(separator: "/", omittingEmptySubsequences: false)
            try require(parts.count == 2
                        && ["PlugIns", "Extensions"].contains(parts[0])
                        && parts[1].hasSuffix(".appex")
                        && parts[1].count > 6
                        && isSafeComponent(String(parts[1])), "extension path")
        }
    }
}

// MARK: - Bounded Regular-File Artifact Verifier

/// Streams a downloaded file through one non-symlink descriptor (`O_NOFOLLOW`) and checks
/// regular-file status, hardlink count, exact size, and exact SHA-256 without loading all bytes into RAM.
/// Structural ZIP/package inspection stays in `ContainerEngine`.
public enum UpdateArtifactVerifier {
    public static func verifyFile(
        at url: URL,
        expected: PackageDigest,
        checkCancelled: (() throws -> Void)? = nil
    ) throws {
        guard (1...UpdateTrust.maxArtifactBytes).contains(expected.size) else {
            throw UpdateReleaseError.artifactWrongSize
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw UpdateReleaseError.artifactUnreadable }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1 else {
            throw UpdateReleaseError.artifactNotRegularFile
        }
        guard info.st_size == off_t(expected.size) else {
            throw UpdateReleaseError.artifactWrongSize
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var offset: Int64 = 0
        while offset < Int64(expected.size) {
            try checkCancelled?()
            let toRead = min(buffer.count, expected.size - Int(offset))
            let count = buffer.withUnsafeMutableBytes { ptr in
                pread(fd, ptr.baseAddress, toRead, off_t(offset))
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw UpdateReleaseError.artifactUnreadable }
            hasher.update(data: Data(buffer[..<count]))
            offset += Int64(count)
        }
        let actualSHA = updateHex(hasher.finalize())
        guard actualSHA == expected.sha256.lowercased() else {
            throw UpdateReleaseError.artifactWrongHash
        }
    }

    public static func readBoundedRegularFile(at url: URL, maxBytes: Int) throws -> Data {
        guard maxBytes > 0 else { throw UpdateReleaseError.tooLarge }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw UpdateReleaseError.artifactUnreadable }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1 else {
            throw UpdateReleaseError.artifactNotRegularFile
        }
        guard info.st_size >= 0, info.st_size <= off_t(maxBytes) else {
            throw UpdateReleaseError.tooLarge
        }

        var data = Data()
        let expectedSize = Int(info.st_size)
        data.reserveCapacity(expectedSize)
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count < expectedSize {
            let toRead = min(buffer.count, expectedSize - data.count)
            let count = buffer.withUnsafeMutableBytes { ptr in
                pread(fd, ptr.baseAddress, toRead, off_t(data.count))
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw UpdateReleaseError.artifactUnreadable }
            data.append(contentsOf: buffer[..<count])
        }
        return data
    }
}

// MARK: - Helpers

public func updateHex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
    digest.map { String(format: "%02x", $0) }.joined()
}

public func isReleaseIdentifier(_ text: String) -> Bool {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    return text.utf8.count <= 155 && parts.count >= 2 && parts.allSatisfy { part in
        !part.isEmpty && part.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
        }
    }
}
