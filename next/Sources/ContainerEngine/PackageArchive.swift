// Reads entries of a package (a ZIP archive) through one open file, without unpacking it. Only the plain layout that
// iOS packages use: stored or deflated entries, no encryption, no multi-part archives, no ZIP64.

import Compression
import ContinuumCore
import Foundation

struct PackageArchive {
    struct Entry {
        let name: String
        let method: Int
        let crc: UInt32
        let packedSize: Int
        let size: Int
        let headerOffset: Int
        /// Unix mode from the directory entry, when the archive was made on a Unix system.
        let mode: UInt32
        var isFolder: Bool { name.hasSuffix("/") }
        var isLink: Bool { mode & 0o170000 == 0o120000 }
        var isExecutable: Bool { mode & 0o111 != 0 }
    }

    static let maxEntries = 100_000
    static let maxEntryBytes = 512 * 1024 * 1024

    let handle: FileHandle
    let size: Int
    let entries: [String: Entry]

    static func fail(_ why: String) -> EngineError { EngineError(.container, .invalidPackage, "The package can't be read (\(why)).") }

    init(url: URL) throws {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw Self.fail("can't open it") }
        self.handle = handle
        size = Int(try handle.seekToEnd())
        guard size >= 22 else { throw Self.fail("too short") }
        // The end record is within the last 64 KiB + 22 bytes (its comment is at most 65535 bytes).
        let tailStart = max(0, size - 65_557)
        let tail = try Self.read(handle, at: tailStart, count: size - tailStart)
        guard let end = stride(from: tail.count - 22, through: 0, by: -1).first(where: { tail.u32($0) == 0x0605_4B50 }) else {
            throw Self.fail("no end record")
        }
        let count = Int(tail.u16(end + 10)), length = Int(tail.u32(end + 12)), start = Int(tail.u32(end + 16))
        guard tail.u16(end + 4) == 0, tail.u16(end + 6) == 0, count == Int(tail.u16(end + 8)) else { throw Self.fail("a multi-part archive") }
        guard count != 0xFFFF, length != 0xFFFF_FFFF, start != 0xFFFF_FFFF else { throw Self.fail("ZIP64") }
        guard count <= Self.maxEntries, start + length <= tailStart + end else { throw Self.fail("directory bounds") }
        let directory = try Self.read(handle, at: start, count: length)
        var entries: [String: Entry] = [:]
        var at = 0
        for _ in 0..<count {
            guard at + 46 <= directory.count, directory.u32(at) == 0x0201_4B50 else { throw Self.fail("directory entry") }
            let flags = Int(directory.u16(at + 8)), method = Int(directory.u16(at + 10))
            let nameLength = Int(directory.u16(at + 28)), extraLength = Int(directory.u16(at + 30)), commentLength = Int(directory.u16(at + 32))
            guard at + 46 + nameLength + extraLength + commentLength <= directory.count else { throw Self.fail("directory entry") }
            guard flags & 1 == 0 else { throw Self.fail("an encrypted entry") }
            guard method == 0 || method == 8 else { throw Self.fail("compression method \(method)") }
            guard let name = String(data: directory.subdata(in: (at + 46)..<(at + 46 + nameLength)), encoding: .utf8) else {
                throw Self.fail("an entry name")
            }
            let entry = Entry(name: name, method: method, crc: directory.u32(at + 16), packedSize: Int(directory.u32(at + 20)),
                              size: Int(directory.u32(at + 24)), headerOffset: Int(directory.u32(at + 42)),
                              mode: directory.u16(at + 4) >> 8 == 3 ? directory.u32(at + 38) >> 16 : 0)
            guard entries.updateValue(entry, forKey: name) == nil else { throw Self.fail("a repeated entry") }
            at += 46 + nameLength + extraLength + commentLength
        }
        self.entries = entries
    }

    /// The bytes of one file, checked against its recorded size and CRC-32.
    func data(_ name: String) throws -> Data {
        guard let entry = entries[name], !entry.isFolder else { throw Self.fail("\(name) is missing") }
        guard entry.size <= Self.maxEntryBytes, entry.packedSize <= Self.maxEntryBytes else { throw Self.fail("\(name) is too large") }
        let local = try Self.read(handle, at: entry.headerOffset, count: 30)
        guard local.u32(0) == 0x0403_4B50 else { throw Self.fail("a local header") }
        let dataStart = entry.headerOffset + 30 + Int(local.u16(26)) + Int(local.u16(28))
        guard dataStart + entry.packedSize <= size else { throw Self.fail("entry bounds") }
        let packed = try Self.read(handle, at: dataStart, count: entry.packedSize)
        let out: Data
        if entry.method == 0 {
            out = packed
        } else if entry.size == 0 {
            out = Data()
        } else {
            var buffer = Data(count: entry.size)
            let written = buffer.withUnsafeMutableBytes { target in
                packed.withUnsafeBytes { source in
                    compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, entry.size,
                                              source.bindMemory(to: UInt8.self).baseAddress!, packed.count, nil, COMPRESSION_ZLIB)
                }
            }
            guard written == entry.size else { throw Self.fail("\(name) doesn't inflate to its size") }
            out = buffer
        }
        guard out.count == entry.size, CRC32.of(out) == entry.crc else { throw Self.fail("\(name) is damaged") }
        return out
    }

    static func read(_ handle: FileHandle, at offset: Int, count: Int) throws -> Data {
        try handle.seek(toOffset: UInt64(offset))
        guard let data = try handle.read(upToCount: count), data.count == count else { throw fail("truncated") }
        return data
    }
}

enum CRC32 {
    static let table: [UInt32] = (0..<256).map { n in
        (0..<8).reduce(UInt32(n)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    }

    static func of(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { bytes in
            for byte in bytes { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        }
        return crc ^ 0xFFFF_FFFF
    }
}

extension Data {
    func u16(_ at: Int) -> UInt16 { UInt16(self[startIndex + at]) | UInt16(self[startIndex + at + 1]) << 8 }
    func u32(_ at: Int) -> UInt32 { UInt32(u16(at)) | UInt32(u16(at + 2)) << 16 }
    func b32(_ at: Int) -> UInt32 {
        (UInt32(self[startIndex + at]) << 24) | (UInt32(self[startIndex + at + 1]) << 16)
            | (UInt32(self[startIndex + at + 2]) << 8) | UInt32(self[startIndex + at + 3])
    }
}
