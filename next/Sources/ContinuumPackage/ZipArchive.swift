// From ChatGPT's mac/Sources/ContinuumMacCore/ZipArchive.swift at 418dacb9c9dec6667afd6308ca5df4262f7fd30e.
// Adapted for Continuum Next: it reads through a ByteSource (a file, in bounded pieces, or Data), so a large package
// isn't held in memory on iOS, and each entry keeps its Unix mode. Every check is unchanged.
import Compression
import Foundation

// A read-only ZIP reader for app packages: the central directory, checked as a whole before anything is read, and
// single entries inflated in memory with their size and CRC-32 checked. It never writes or extracts to disk.
// Refused, not repaired: ZIP64, encryption, data descriptors, methods other than stored and deflate, several disks,
// anything after the directory's end record, local headers that disagree with the directory (flags, method, sizes,
// CRC, name), names that could leave a folder or mean two files at once, a file with the name of a folder (case and
// Unicode folded), links, entries whose data overlap or lie outside the file, and sizes or ratios past the limits.
// `verifyAll` reads every entry and checks its CRC-32; without it only the entries read are checked. This reader is
// for inspection: extracting for signing is a reviewed adapter's job, on a private staged copy.
public enum ZipProblem: Error, Equatable, Sendable {
    case notAZip
    case unsupported(String)
    case damaged(String)
    case unsafeName(String)
    case duplicate(String)
    case link(String)
    case tooLarge(String)
}

public struct ZipLimits: Sendable {
    public var entries = 100_000
    public var nameBytes = 1024
    public var depth = 64
    public var total: UInt64 = 8 << 30          // All entries, uncompressed.
    public var ratio: UInt64 = 1000              // Uncompressed : compressed, per deflated entry.
    public var read = 64 << 20                   // One entry read into memory.
    public init() {}
}

/// Where an archive's bytes come from: the whole package in memory, or a file read in bounded pieces.
public protocol ByteSource: Sendable {
    var count: Int { get }
    func bytes(_ range: Range<Int>) throws -> Data
}

public struct DataSource: ByteSource {
    let data: Data
    public init(_ data: Data) { self.data = Data(data) }
    public var count: Int { data.count }
    public func bytes(_ range: Range<Int>) throws -> Data {
        guard range.lowerBound >= 0, range.upperBound <= data.count else { throw ZipProblem.damaged("read outside the file") }
        return data.subdata(in: range)
    }
}

/// Reads a file in pieces. The caller binds the file's digest to what was read (see PackageInspection).
public final class FileSource: ByteSource, @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    public let count: Int

    public init(_ url: URL) throws {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw ZipProblem.notAZip }
        self.handle = handle
        count = Int(try handle.seekToEnd())
    }

    deinit { try? handle.close() }

    public func bytes(_ range: Range<Int>) throws -> Data {
        guard range.lowerBound >= 0, range.upperBound <= count else { throw ZipProblem.damaged("read outside the file") }
        lock.lock(); defer { lock.unlock() }
        try handle.seek(toOffset: UInt64(range.lowerBound))
        guard let data = try handle.read(upToCount: range.count), data.count == range.count else {
            throw ZipProblem.damaged("the file is shorter than it said")
        }
        return data
    }
}

public struct ZipEntry: Equatable, Sendable {
    public let name: String
    public let isDirectory: Bool
    /// The Unix mode from the directory, when the archive was made on a Unix system; 0 otherwise.
    public let mode: UInt32
    public var isExecutable: Bool { mode & 0o111 != 0 }
    public let method: UInt16
    public let crc: UInt32
    public let compressedSize: UInt64
    public let size: UInt64
    let headerOffset: UInt64
    let dataOffset: UInt64
}

public struct ZipArchive: Sendable {
    public let entries: [ZipEntry]
    public let limits: ZipLimits
    private let source: ByteSource
    private let byName: [String: Int]

    public init(data: Data, limits: ZipLimits = ZipLimits()) throws {
        try self.init(source: DataSource(data), limits: limits)
    }

    public init(source: ByteSource, limits: ZipLimits = ZipLimits()) throws {
        self.source = source
        self.limits = limits
        let n = source.count
        guard n >= 22 else { throw ZipProblem.notAZip }
        // The end record: the last one whose comment reaches exactly to the end of the file. The tail is read once
        // (the last 64 KiB + 22 bytes, plus 20 for a ZIP64 locator); offsets into it are relative to `base`.
        let base = max(0, n - 22 - 0xFFFF - 20)
        let tail = try source.bytes(base ..< n)
        var end: Int?
        var at = n - 22
        while at >= max(0, n - 22 - 0xFFFF) {
            if tail.u32(at - base) == 0x0605_4B50, at + 22 + Int(tail.u16(at - base + 20)) == n { end = at; break }
            at -= 1
        }
        guard let e = end else {
            let head = try source.bytes(0 ..< min(4, n))
            throw head.count >= 4 && head.u32(0) == 0x0403_4B50 ? ZipProblem.damaged("no end record at the end") : ZipProblem.notAZip
        }
        let r = e - base
        let disk = tail.u16(r + 4), cdDisk = tail.u16(r + 6), here = tail.u16(r + 8), count = tail.u16(r + 10)
        let cdSize = UInt64(tail.u32(r + 12)), cdOffset = UInt64(tail.u32(r + 16))
        if count == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF { throw ZipProblem.unsupported("ZIP64") }
        if r >= 20, tail.u32(r - 20) == 0x0706_4B50 { throw ZipProblem.unsupported("ZIP64") }
        guard disk == 0, cdDisk == 0, here == count else { throw ZipProblem.unsupported("several disks") }
        guard Int(count) <= limits.entries else { throw ZipProblem.tooLarge("\(count) entries") }
        guard cdOffset + cdSize == UInt64(e) else { throw ZipProblem.damaged("directory doesn't end at its end record") }
        // The directory, read once. It can't be larger than its entries' headers with the longest names and fields.
        guard cdSize <= UInt64(count) * UInt64(46 + limits.nameBytes + 0xFFFF + 0xFFFF) else { throw ZipProblem.damaged("directory size") }
        let cd = try source.bytes(Int(cdOffset) ..< e)
        let cdBase = Int(cdOffset)

        var list: [ZipEntry] = []
        var names: [String: Int] = [:]
        var folded: Set<String> = []
        var files: Set<String> = [], folders: Set<String> = []
        var total: UInt64 = 0
        var p = Int(cdOffset)
        for _ in 0..<count {
            guard p + 46 <= e, cd.u32(p - cdBase) == 0x0201_4B50 else { throw ZipProblem.damaged("directory entry") }
            let madeBy = cd.u16(p - cdBase + 4) >> 8, flags = cd.u16(p - cdBase + 8), method = cd.u16(p - cdBase + 10)
            let crc = cd.u32(p - cdBase + 16), csize = UInt64(cd.u32(p - cdBase + 20)), usize = UInt64(cd.u32(p - cdBase + 24))
            let nameLength = Int(cd.u16(p - cdBase + 28)), extra = Int(cd.u16(p - cdBase + 30)), comment = Int(cd.u16(p - cdBase + 32))
            let startDisk = cd.u16(p - cdBase + 34), external = cd.u32(p - cdBase + 38), offset = UInt64(cd.u32(p - cdBase + 42))
            let next = p + 46 + nameLength + extra + comment
            guard next <= e else { throw ZipProblem.damaged("directory entry") }
            guard nameLength <= limits.nameBytes else { throw ZipProblem.unsafeName("a name of \(nameLength) bytes") }
            guard let name = String(data: cd.subdata(in: p - cdBase + 46 ..< p - cdBase + 46 + nameLength), encoding: .utf8) else {
                throw ZipProblem.unsafeName("a name that isn't UTF-8")
            }
            if csize == 0xFFFF_FFFF || usize == 0xFFFF_FFFF || offset == 0xFFFF_FFFF { throw ZipProblem.unsupported("ZIP64") }
            if flags & 0x0001 != 0 || flags & 0x0040 != 0 { throw ZipProblem.unsupported("encryption") }
            if flags & 0x0008 != 0 { throw ZipProblem.unsupported("data descriptors") }
            guard method == 0 || method == 8 else { throw ZipProblem.unsupported("compression method \(method)") }
            guard startDisk == 0 else { throw ZipProblem.unsupported("several disks") }
            let isDirectory = name.hasSuffix("/")
            try ZipArchive.check(name: isDirectory ? String(name.dropLast()) : name, limits: limits)
            if madeBy == 3, (external >> 16) & 0o170000 == 0o120000 { throw ZipProblem.link(name) }
            let mode = madeBy == 3 ? external >> 16 : 0
            if isDirectory, usize != 0 { throw ZipProblem.damaged("a folder with contents: \(name)") }
            if method == 0, csize != usize { throw ZipProblem.damaged("stored sizes differ: \(name)") }
            if method == 8, usize > csize * limits.ratio + 65536 { throw ZipProblem.tooLarge("compression ratio of \(name)") }
            total += usize
            guard total <= limits.total else { throw ZipProblem.tooLarge("uncompressed size") }
            guard names[name] == nil else { throw ZipProblem.duplicate(name) }
            let key = (isDirectory ? String(name.dropLast()) : name).precomposedStringWithCanonicalMapping.lowercased()
            if isDirectory {
                guard !files.contains(key) else { throw ZipProblem.duplicate(name) }
                folders.insert(key)
            } else {
                guard folded.insert(key).inserted, !folders.contains(key) else { throw ZipProblem.duplicate(name) }
                files.insert(key)
            }
            var parent = Substring(key)
            while let slash = parent.lastIndex(of: "/") {
                parent = parent[..<slash]
                guard !files.contains(String(parent)) else { throw ZipProblem.duplicate(name) }
                folders.insert(String(parent))
            }
            // Its local header: inside the file, before the directory, with the same name.
            let h = Int(offset)
            guard offset + 30 <= cdOffset else { throw ZipProblem.damaged("local header of \(name)") }
            let local = try source.bytes(h ..< h + 30)
            guard local.u32(0) == 0x0403_4B50 else { throw ZipProblem.damaged("local header of \(name)") }
            let ln = Int(local.u16(26)), le = Int(local.u16(28))
            let start = offset + 30 + UInt64(ln) + UInt64(le)
            guard start + csize <= cdOffset, ln <= limits.nameBytes,
                  try source.bytes(h + 30 ..< h + 30 + ln) == cd.subdata(in: p - cdBase + 46 ..< p - cdBase + 46 + nameLength),
                  local.u16(6) == flags, local.u16(8) == method, local.u32(14) == crc,
                  UInt64(local.u32(18)) == csize, UInt64(local.u32(22)) == usize
            else { throw ZipProblem.damaged("local header of \(name)") }
            names[name] = list.count
            list.append(ZipEntry(name: name, isDirectory: isDirectory, mode: mode, method: method, crc: crc, compressedSize: csize, size: usize,
                                 headerOffset: offset, dataOffset: start))
            p = next
        }
        guard p == e else { throw ZipProblem.damaged("directory size") }
        // No two entries share bytes.
        let ordered = list.sorted { $0.headerOffset < $1.headerOffset }
        for (a, b) in zip(ordered, ordered.dropFirst()) where a.dataOffset + a.compressedSize > b.headerOffset {
            throw ZipProblem.damaged("entries overlap: \(a.name)")
        }
        entries = list
        byName = names
    }

    // A relative path of plain components: no absolute path, backslash, NUL, ".", ".." or empty component.
    static func check(name: String, limits: ZipLimits) throws {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\"), !name.contains("\u{0}"),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw ZipProblem.unsafeName(name) }
        guard parts.count <= limits.depth else { throw ZipProblem.tooLarge("depth of \(name)") }
    }

    public func entry(_ name: String) -> ZipEntry? { byName[name].map { entries[$0] } }

    // Every file entry read in full, its size and CRC-32 checked: the whole archive, not only what was looked at.
    public func verifyAll() throws {
        for e in entries where !e.isDirectory { _ = try read(e) }
    }

    // The bytes of one entry, its size and CRC-32 checked.
    public func read(_ entry: ZipEntry) throws -> Data {
        guard entry.size <= UInt64(limits.read) else { throw ZipProblem.tooLarge("\(entry.name) to read") }
        guard entry.compressedSize <= UInt64(limits.read) else { throw ZipProblem.tooLarge("\(entry.name) to read") }
        let raw = try source.bytes(Int(entry.dataOffset) ..< Int(entry.dataOffset + entry.compressedSize))
        let out: Data
        if entry.method == 0 {
            out = raw
        } else if raw.isEmpty {
            throw ZipProblem.damaged("no data for \(entry.name)")
        } else {
            let size = Int(entry.size)
            var buffer = Data(count: size + 1)
            let written = buffer.withUnsafeMutableBytes { dst in
                raw.withUnsafeBytes { src in
                    compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size + 1,
                                              src.bindMemory(to: UInt8.self).baseAddress!, raw.count, nil, COMPRESSION_ZLIB)
                }
            }
            guard written == size else { throw ZipProblem.damaged("size of \(entry.name)") }
            out = buffer.prefix(size)
        }
        guard UInt64(out.count) == entry.size else { throw ZipProblem.damaged("size of \(entry.name)") }
        guard CRC32.of(out) == entry.crc else { throw ZipProblem.damaged("checksum of \(entry.name)") }
        return out
    }
}

enum CRC32 {
    static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func of(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for byte in data { c = table[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}

extension Data {
    func u16(_ at: Int) -> UInt16 {
        guard at >= 0, at + 2 <= count else { return 0 }
        let i = startIndex + at
        return UInt16(self[i]) | UInt16(self[i + 1]) << 8
    }

    func u32(_ at: Int) -> UInt32 {
        guard at >= 0, at + 4 <= count else { return 0 }
        let i = startIndex + at
        return UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
}
