// From qualification/phase4/UpdateFile.swift at 418dacb9c9dec6667afd6308ca5df4262f7fd30e (our own update work, #37 and later), unchanged.
import Foundation
#if canImport(Darwin)
import Darwin
#endif

// Small file helpers shared by the update records.
enum UpdateFile {
    struct Unusable: Error {}

    // Checks and reads the same open file: no links, pipes or endless files.
    static func read(_ url: URL, maxBytes: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Unusable() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxBytes else { throw Unusable() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = pread(fd, &buffer, buffer.count, off_t(data.count))
            if count < 0, errno == EINTR { continue }
            guard count >= 0, data.count + count <= maxBytes else { throw Unusable() }
            if count == 0 { return data }
            data.append(contentsOf: buffer[..<count])
        }
    }

    // Replaces the file in one step, and returns only once it is on disk.
    // `placed` runs when the new file is there, even if flushing then fails, so
    // that the caller never goes on with an older state than the file has.
    static func write(_ data: Data, to url: URL, placed: () -> Void = {}) throws {
        let folder = url.deletingLastPathComponent()
        let temporary = folder.appendingPathComponent("\(url.lastPathComponent).\(UUID().uuidString).tmp").path
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Unusable() }
        defer { close(fd) }
        guard writeAll(fd, data), flush(fd), rename(temporary, url.path) == 0 else {
            unlink(temporary)
            throw Unusable()
        }
        placed()
        try flushFolder(folder)
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let count = Foundation.write(fd, bytes.baseAddress! + done, bytes.count - done)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                done += count
            }
            return true
        }
    }

    static func flush(_ fd: Int32) -> Bool {
        #if os(Linux)
        return fsync(fd) == 0
        #else
        return fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0
        #endif
    }

    static func flushFolder(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Unusable() }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw Unusable() }
    }

    // A real folder at the end of a path the app did not redirect. Links that
    // belong to the system, like /var, are fine.
    static func isRealFolder(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
        var folder = url.standardizedFileURL.deletingLastPathComponent()
        while folder.path != "/" {
            if lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK, info.st_uid != 0 { return false }
            folder = folder.deletingLastPathComponent()
        }
        return true
    }

    // Changes whenever the content was written.
    static func version(_ info: stat) -> [Int] {
        #if os(Linux)
        let time = info.st_mtim
        #else
        let time = info.st_mtimespec
        #endif
        return [Int(info.st_size), Int(time.tv_sec), Int(time.tv_nsec)]
    }
}
