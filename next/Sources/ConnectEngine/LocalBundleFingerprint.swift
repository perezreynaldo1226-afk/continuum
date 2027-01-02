import ContinuumCore
import CryptoKit
import Darwin
import Foundation

/// A separate, deterministic directory fingerprint for a private, staged Sentinel
/// .app. This is not the original IPA digest or a code-signature verifier.
/// Version 1: domain separator, then sorted name, kind, mode, and file length/bytes.
/// Only plain directories and single-link regular files are supported.
public enum LocalBundleFingerprint {
    public static let scheme = "continuum-local-bundle-v1"
    private static let limit = 64 * 1024 * 1024
    private static let entryLimit = 1024

    public static func read(app: URL, in staging: URL) throws -> PackageDigest {
        let stage = staging.standardizedFileURL
        let bundle = app.standardizedFileURL
        guard app.isFileURL, staging.isFileURL, bundle.pathExtension == "app",
              bundle.deletingLastPathComponent().path == stage.path else { throw refused() }
        var stageStat = stat()
        guard lstat(stage.path, &stageStat) == 0, kind(stageStat) == mode_t(S_IFDIR) else { throw refused() }
        var hash = SHA256()
        hash.update(data: Data((scheme + "\n").utf8))
        var count = 0, bytes = 0
        try visit(bundle, relative: "", hash: &hash, count: &count, bytes: &bytes)
        guard count > 1, bytes > 0 else { throw refused() }
        return PackageDigest(size: bytes, sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private static func kind(_ info: stat) -> mode_t { info.st_mode & mode_t(S_IFMT) }

    private static func visit(_ url: URL, relative: String, hash: inout SHA256,
                              count: inout Int, bytes: inout Int) throws {
        var info = stat()
        guard count < entryLimit, relative.utf8.count <= 1024, lstat(url.path, &info) == 0 else { throw refused() }
        count += 1
        let type = kind(info)
        guard type == mode_t(S_IFDIR) || type == mode_t(S_IFREG), !relative.isEmpty || type == mode_t(S_IFDIR) else { throw refused() }
        frame(Data(relative.utf8), hash: &hash)
        frame(Data((type == mode_t(S_IFDIR) ? "directory" : "file").utf8), hash: &hash)
        number(UInt64(info.st_mode & 0o777), hash: &hash)
        if type == mode_t(S_IFDIR) {
            let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [])
                .sorted { $0.lastPathComponent.utf8.lexicographicallyPrecedes($1.lastPathComponent.utf8) }
            for child in children {
                let name = child.lastPathComponent
                guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\"),
                      !name.contains("\0") else { throw refused() }
                try visit(child, relative: relative.isEmpty ? name : relative + "/" + name,
                          hash: &hash, count: &count, bytes: &bytes)
            }
            return
        }
        guard info.st_nlink == 1, info.st_size >= 0, info.st_size <= Int64(limit - bytes) else { throw refused() }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw refused() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var opened = stat()
        guard fstat(fd, &opened) == 0, kind(opened) == mode_t(S_IFREG), opened.st_nlink == 1,
              opened.st_dev == info.st_dev, opened.st_ino == info.st_ino, opened.st_size == info.st_size,
              opened.st_mode == info.st_mode else { throw refused() }
        number(UInt64(opened.st_size), hash: &hash)
        var read = 0
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            guard chunk.count <= Int(opened.st_size) - read else { throw refused() }
            hash.update(data: chunk)
            read += chunk.count
        }
        var after = stat()
        guard read == Int(opened.st_size), fstat(fd, &after) == 0, after.st_size == opened.st_size,
              after.st_mtimespec.tv_sec == opened.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == opened.st_mtimespec.tv_nsec, after.st_mode == opened.st_mode,
              after.st_nlink == 1 else { throw refused() }
        bytes += read
    }

    private static func number(_ value: UInt64, hash: inout SHA256) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { hash.update(data: Data($0)) }
    }

    private static func frame(_ data: Data, hash: inout SHA256) {
        number(UInt64(data.count), hash: &hash)
        hash.update(data: data)
    }

    private static func refused() -> EngineError {
        EngineError(.connect, .invalidPackage, "The staged local fixture bundle is missing, changed, linked, or outside its size limit.")
    }
}
