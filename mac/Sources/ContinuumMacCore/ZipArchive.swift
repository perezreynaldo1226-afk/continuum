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

public struct ZipEntry: Equatable, Sendable {
    public let name: String
    public let isDirectory: Bool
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
    private let data: Data
    private let byName: [String: Int]

    public init(data: Data, limits: ZipLimits = ZipLimits()) throws {
        self.data = data
        self.limits = limits
        let n = data.count
        guard n >= 22 else { throw ZipProblem.notAZip }
        // The end record: the last one whose comment reaches exactly to the end of the file.
        var end: Int?
        var at = n - 22
        while at >= max(0, n - 22 - 0xFFFF) {
            if data.u32(at) == 0x0605_4B50, at + 22 + Int(data.u16(at + 20)) == n { end = at; break }
            at -= 1
        }
        guard let e = end else {
            throw data.count >= 4 && data.u32(0) == 0x0403_4B50 ? ZipProblem.damaged("no end record at the end") : ZipProblem.notAZip
        }
        let disk = data.u16(e + 4), cdDisk = data.u16(e + 6), here = data.u16(e + 8), count = data.u16(e + 10)
        let cdSize = UInt64(data.u32(e + 12)), cdOffset = UInt64(data.u32(e + 16))
        if count == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF { throw ZipProblem.unsupported("ZIP64") }
        if e >= 20, data.u32(e - 20) == 0x0706_4B50 { throw ZipProblem.unsupported("ZIP64") }
        guard disk == 0, cdDisk == 0, here == count else { throw ZipProblem.unsupported("several disks") }
        guard Int(count) <= limits.entries else { throw ZipProblem.tooLarge("\(count) entries") }
        guard cdOffset + cdSize == UInt64(e) else { throw ZipProblem.damaged("directory doesn't end at its end record") }

        var list: [ZipEntry] = []
        var names: [String: Int] = [:]
        var folded: Set<String> = []
        var files: Set<String> = [], folders: Set<String> = []
        var total: UInt64 = 0
        var p = Int(cdOffset)
        for _ in 0..<count {
            guard p + 46 <= e, data.u32(p) == 0x0201_4B50 else { throw ZipProblem.damaged("directory entry") }
            let madeBy = data.u16(p + 4) >> 8, flags = data.u16(p + 8), method = data.u16(p + 10)
            let crc = data.u32(p + 16), csize = UInt64(data.u32(p + 20)), usize = UInt64(data.u32(p + 24))
            let nameLength = Int(data.u16(p + 28)), extra = Int(data.u16(p + 30)), comment = Int(data.u16(p + 32))
            let startDisk = data.u16(p + 34), external = data.u32(p + 38), offset = UInt64(data.u32(p + 42))
            let next = p + 46 + nameLength + extra + comment
            guard next <= e else { throw ZipProblem.damaged("directory entry") }
            guard nameLength <= limits.nameBytes else { throw ZipProblem.unsafeName("a name of \(nameLength) bytes") }
            guard let name = String(data: data.subdata(in: p + 46 ..< p + 46 + nameLength), encoding: .utf8) else {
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
            guard offset + 30 <= cdOffset, data.u32(h) == 0x0403_4B50 else { throw ZipProblem.damaged("local header of \(name)") }
            let ln = Int(data.u16(h + 26)), le = Int(data.u16(h + 28))
            let start = offset + 30 + UInt64(ln) + UInt64(le)
            guard start + csize <= cdOffset, data.subdata(in: h + 30 ..< h + 30 + ln) == data.subdata(in: p + 46 ..< p + 46 + nameLength),
                  data.u16(h + 6) == flags, data.u16(h + 8) == method, data.u32(h + 14) == crc,
                  UInt64(data.u32(h + 18)) == csize, UInt64(data.u32(h + 22)) == usize
            else { throw ZipProblem.damaged("local header of \(name)") }
            names[name] = list.count
            list.append(ZipEntry(name: name, isDirectory: isDirectory, method: method, crc: crc, compressedSize: csize, size: usize,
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
        let raw = data.subdata(in: Int(entry.dataOffset) ..< Int(entry.dataOffset + entry.compressedSize))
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
