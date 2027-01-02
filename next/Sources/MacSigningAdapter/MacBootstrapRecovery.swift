#if os(macOS)
import ContinuumCore
import CryptoKit
import Darwin
import Foundation
import SigningEngine

/// Private, immutable first-setup receipts. No account tokens, passwords, or
/// private key material. Profiles contain device identifiers and public certs.
public enum MacBootstrapRecovery {
    public enum Phase: Equatable, Sendable {
        case newRequest, registrationReserved, profileRequestReserved, legacyOrUncertain
    }

    private static let marker = Data("continuum-bootstrap-v2\n".utf8)
    private static let maximumProfile = 4 * 1024 * 1024
    private static func refused() -> EngineError {
        EngineError(.signing, .profile, "The private setup recovery record could not be verified.")
    }

    public static func directory() throws -> URL {
        guard let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { throw refused() }
        return root.appendingPathComponent("ContinuumNext/mac-account-trial/profile-attempts/bootstrap", isDirectory: true)
    }

    private static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func requestKey(identifier: String, team: String) throws -> String {
        _ = try SigningEntitlementPolicy.continuumGroups(team: team)
        guard identifier == "org.continuum.next." + team else { throw refused() }
        return hash(identifier)
    }

    public static func profileKey(plan: MacBootstrapReview) throws -> String {
        guard plan.pin.hostedGroupContract, plan.parts.count == 1, let part = plan.parts.first,
              part.originalIdentifier == "org.continuum.next", part.path.isEmpty,
              UUID(uuidString: plan.device.value) != nil,
              hex(plan.identity.id, count: 40), hex(plan.pin.sha256, count: 64), hex(plan.pin.revision, count: 40),
              plan.report.digest == PackageDigest(size: plan.pin.size, sha256: plan.pin.sha256) else { throw refused() }
        let key = try requestKey(identifier: part.installedIdentifier, team: plan.team)
        return hash([key, plan.pin.revision, plan.pin.sha256, plan.device.value.lowercased(), plan.identity.id].joined(separator: "\n"))
    }

    private static func hex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    }

    // All file access after opening the final directory is relative to this fd.
    // Refuse a directory shared with another user or a symlink at the final path.
    private static func withDirectory<T>(_ directory: URL, create: Bool, missing: T,
                                         body: (Int32) throws -> T) throws -> T {
        if create {
            // Persist newly created directory entries as well as the eventual
            // record inside them. The first existing ancestor stops the walk.
            let fm = FileManager.default
            var missingParents: [URL] = []
            var cursor = directory
            while !fm.fileExists(atPath: cursor.path) {
                let parent = cursor.deletingLastPathComponent()
                guard parent.path != cursor.path else { throw refused() }
                missingParents.append(parent); cursor = parent
            }
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            for parent in missingParents {
                let parentFD = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard parentFD >= 0 else { throw refused() }
                let result = fsync(parentFD); close(parentFD)
                guard result == 0 else { throw refused() }
            }
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && !create && errno == ENOENT { return missing }
        guard fd >= 0 else { throw refused() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw refused() }
        return try body(fd)
    }

    /// Bounded read with no following links, no blocking on a special file,
    /// and no acceptance of a world/group-readable or hard-linked record.
    private static func read(_ parent: Int32, _ name: String, maximum: Int) throws -> Data? {
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw refused() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1,
              info.st_size >= 0, info.st_size <= off_t(maximum) else { throw refused() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var bytes = Data()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            guard chunk.count <= maximum - bytes.count else { throw refused() }
            bytes.append(chunk)
        }
        guard bytes.count == Int(info.st_size) else { throw refused() }
        return bytes
    }

    /// Write/fsync a private staging file, then publish without replacing an
    /// existing record. A crash during publication fails closed on read.
    private static func publish(_ bytes: Data, parent: Int32, name: String) throws {
        let temp = ".stage-" + UUID().uuidString
        let fd = openat(parent, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw refused() }
        defer { close(fd); _ = unlinkat(parent, temp, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: bytes)
        guard fsync(fd) == 0, linkat(parent, temp, parent, name, 0) == 0,
              unlinkat(parent, temp, 0) == 0, fsync(parent) == 0 else { throw refused() }
    }

    public static func phase(identifier: String, team: String, directory: URL) throws -> Phase {
        let key = try requestKey(identifier: identifier, team: team)
        return try withDirectory(directory, create: false, missing: Phase.newRequest) { parent in
            let first = try read(parent, key + ".attempt", maximum: 128)
            let profile = try read(parent, key + ".profile-request", maximum: 128)
            if first == nil && profile == nil { return .newRequest }
            if first == marker && profile == nil { return .registrationReserved }
            if first == marker && profile == marker { return .profileRequestReserved }
            return .legacyOrUncertain
        }
    }

    /// Same filename as the previous one-shot registration reservation.
    /// Old empty markers remain blocked; they cannot establish which phase ran.
    public static func reserveRegistration(identifier: String, team: String, directory: URL) throws {
        let key = try requestKey(identifier: identifier, team: team)
        try withDirectory(directory, create: true, missing: ()) { parent in
            try publish(marker, parent: parent, name: key + ".attempt")
        }
    }

    public static func reserveProfile(identifier: String, team: String, directory: URL) throws {
        let key = try requestKey(identifier: identifier, team: team)
        let reserved = try withDirectory(directory, create: false, missing: false) { parent in
            guard try read(parent, key + ".attempt", maximum: 128) == marker else { throw refused() }
            try publish(marker, parent: parent, name: key + ".profile-request")
            return true
        }
        guard reserved else { throw refused() }
    }

    /// Cache only after the full signing review succeeds. No replacement of
    /// existing records, even after expiry. Recovery re-runs that entire review.
    public static func save(_ review: MacBootstrapSigningReview, directory: URL) throws {
        let key = try profileKey(plan: review.plan)
        try saveBytes(review.profile.data, key: key, directory: directory)
    }

    // Internal raw operations used by inert filesystem tests; raw bytes never
    // constitute a verified provisioning profile.
    static func saveBytes(_ bytes: Data, key: String, directory: URL) throws {
        guard hex(key, count: 64), !bytes.isEmpty, bytes.count <= maximumProfile else { throw refused() }
        try withDirectory(directory, create: true, missing: ()) { parent in
            if let existing = try read(parent, key + ".profile", maximum: maximumProfile) {
                guard existing == bytes else { throw refused() }
                return
            }
            try publish(bytes, parent: parent, name: key + ".profile")
        }
    }

    static func loadBytes(key: String, directory: URL) throws -> Data? {
        guard hex(key, count: 64) else { throw refused() }
        return try withDirectory(directory, create: false, missing: Optional<Data>.none) { parent in
            try read(parent, key + ".profile", maximum: maximumProfile)
        }
    }

    public static func restore(plan: MacBootstrapReview, directory: URL) throws -> MacBootstrapSigningReview? {
        guard let bytes = try loadBytes(key: profileKey(plan: plan), directory: directory) else { return nil }
        return try MacBootstrapSigning.review(plan: plan, profileBytes: bytes)
    }
}

#endif
