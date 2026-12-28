import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#endif

// Offline contract for updating an installed Continuum in place. Nothing in
// this folder signs, installs, registers, or uses the network or an account.

enum UpdateRole: String, Codable, CaseIterable, Comparable {
    case host, launchApp, liveProcess, share, widget
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

// Extra copies have their own identity and carry no store or extensions.
enum UpdateVariant: String, Codable { case primary, secondary }

struct UpdateManifest: Codable, Equatable {
    struct Artifact: Codable, Equatable {
        let size: Int
        let sha256: String
    }

    struct Bundle: Codable, Equatable {
        let role: UpdateRole
        // Relative to the app folder. Empty for the app itself.
        let path: String
        let identifier: String
    }

    let schema: Int
    let channel: String
    // Only ever goes up. Versions are for people; this decides what is newer.
    let sequence: Int
    let version: String
    let build: String
    let variant: UpdateVariant
    let minimumOS: String
    let expiresAt: Date
    let sources: [String: String]
    let artifact: Artifact
    let bundles: [Bundle]

    var host: Bundle { bundles.first { $0.role == .host }! }

    // The part after the host identifier: "" for the host, ".LiveProcess" for an extension.
    func suffix(of bundle: Bundle) -> String { String(bundle.identifier.dropFirst(host.identifier.count)) }
}

enum UpdateReleaseError: Error, Equatable {
    case tooLarge, malformed, unknownKey, badSignature, unsupportedSchema, invalid(String)
    case wrongChannel, expired, rollback, conflictingRelease, unsupportedOS
}

// The newest release this installation has accepted. Kept so that an older,
// correctly signed release cannot be offered again.
struct AcceptedRelease: Codable, Equatable {
    let sequence: Int
    let digest: String
}

struct VerifiedRelease: Equatable {
    let manifest: UpdateManifest
    let digest: String
    var accepted: AcceptedRelease { .init(sequence: manifest.sequence, digest: digest) }

    fileprivate init(manifest: UpdateManifest, digest: String) {
        self.manifest = manifest
        self.digest = digest
    }
}

struct UpdateTrust {
    static let maxBytes = 256 * 1024
    static let maxArtifactBytes = 1024 * 1024 * 1024
    // Keeps a signature made for something else from being accepted here.
    static let context = Data("Continuum release manifest v1\n".utf8)

    // Publisher keys built into the app. Never taken from the download.
    let keys: [String: Data]
    let channel: String

    private struct Envelope: Codable {
        let keyID: String
        let payload: Data
        let signature: Data
    }

    func verify(_ data: Data, accepted: AcceptedRelease?, os: OperatingSystemVersion, now: Date) throws -> VerifiedRelease {
        guard data.count <= Self.maxBytes else { throw UpdateReleaseError.tooLarge }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else { throw UpdateReleaseError.malformed }
        guard let raw = keys[envelope.keyID],
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { throw UpdateReleaseError.unknownKey }
        guard key.isValidSignature(envelope.signature, for: Self.context + envelope.payload) else { throw UpdateReleaseError.badSignature }

        // Nothing in the payload is looked at before this point.
        struct Version: Codable { let schema: Int }
        guard let version = try? JSONDecoder().decode(Version.self, from: envelope.payload) else { throw UpdateReleaseError.malformed }
        guard version.schema == 1 else { throw UpdateReleaseError.unsupportedSchema }
        guard let manifest = try? JSONDecoder().decode(UpdateManifest.self, from: envelope.payload) else { throw UpdateReleaseError.malformed }
        try Self.validate(manifest)

        guard manifest.channel == channel else { throw UpdateReleaseError.wrongChannel }
        guard manifest.expiresAt > now else { throw UpdateReleaseError.expired }
        let digest = updateHex(SHA256.hash(data: envelope.payload))
        if let accepted {
            guard manifest.sequence >= accepted.sequence else { throw UpdateReleaseError.rollback }
            guard manifest.sequence > accepted.sequence || digest == accepted.digest else { throw UpdateReleaseError.conflictingRelease }
        }
        let needed = manifest.minimumOS.split(separator: ".").map { Int($0)! } + [0, 0]
        guard (os.majorVersion, os.minorVersion, os.patchVersion) >= (needed[0], needed[1], needed[2]) else { throw UpdateReleaseError.unsupportedOS }
        return VerifiedRelease(manifest: manifest, digest: digest)
    }

    private static func validate(_ manifest: UpdateManifest) throws {
        func check(_ condition: Bool, _ what: String) throws {
            guard condition else { throw UpdateReleaseError.invalid(what) }
        }
        func isHex(_ text: String, _ count: Int) -> Bool {
            text.utf8.count == count && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        func isNumber(_ text: Substring) -> Bool { (1...4).contains(text.utf8.count) && text.utf8.allSatisfy { (48...57).contains($0) } }
        func isDotted(_ text: String) -> Bool {
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            return (1...3).contains(parts.count) && parts.allSatisfy(isNumber)
        }
        try check(manifest.sequence > 0, "sequence")
        try check(isDotted(manifest.version) && isDotted(manifest.build), "version")
        try check(isDotted(manifest.minimumOS), "minimum OS")
        try check((1...maxArtifactBytes).contains(manifest.artifact.size) && isHex(manifest.artifact.sha256, 64), "artifact")
        try check(!manifest.sources.isEmpty && manifest.sources.values.allSatisfy { isHex($0, 40) }, "sources")

        let bundles = manifest.bundles
        try check(Set(bundles.map(\.role)).count == bundles.count, "repeated role")
        try check(Set(bundles.map { $0.path.lowercased() }).count == bundles.count, "repeated path")
        try check(Set(bundles.map { $0.identifier.lowercased() }).count == bundles.count, "repeated identifier")
        guard let host = bundles.first(where: { $0.role == .host }), host.path.isEmpty else { throw UpdateReleaseError.invalid("host") }
        for bundle in bundles {
            try check(isUpdateIdentifier(bundle.identifier), "identifier")
            guard bundle.role != .host else { continue }
            try check(bundle.identifier.hasPrefix(host.identifier + "."), "extension identifier")
            let parts = bundle.path.split(separator: "/", omittingEmptySubsequences: false)
            try check(parts.count == 2 && ["PlugIns", "Extensions"].contains(parts[0]) && parts[1].hasSuffix(".appex")
                      && parts[1].count > 6 && UpdatePackage.isSafe(String(parts[1])), "extension path")
        }
        switch manifest.variant {
        // Warm sessions run in LiveProcess, so a release without it is refused.
        case .primary: try check(bundles.contains { $0.role == .liveProcess }, "LiveProcess is missing")
        case .secondary: try check(bundles.count == 1, "extra copy with extensions")
        }
    }
}

func updateHex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
    digest.map { String(format: "%02x", $0) }.joined()
}

func isUpdateIdentifier(_ text: String) -> Bool {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    return text.utf8.count <= 155 && parts.count >= 2 && parts.allSatisfy { part in
        !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }
    }
}

enum UpdatePackageError: Error, Equatable {
    case notRegularFile, wrongSize, wrongHash, unreadable
    case malformedArchive(String), unsafeEntry(String), wrongLayout(String)
}

// Checks a downloaded package against its verified release. The caller keeps
// the file in a private folder; everything is read through one open file.
struct UpdatePackage {
    struct BundleInfo: Equatable {
        let identifier: String
        let version: String
        let build: String
    }

    static let maxEntries = 20_000
    static let maxExpandedBytes = 4 * 1024 * 1024 * 1024
    static let storePath = "Frameworks/SideStoreApp.framework"

    // Relative to the app folder, without a trailing slash.
    let files: Set<String>

    // A name that means the same thing to every unpacker.
    static func isSafe(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".." && component.utf8.count <= 255
            && !component.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || $0 == "/" || $0 == "\\" || $0 == ":" }
    }

    static func inspect(_ url: URL, release: VerifiedRelease) throws -> UpdatePackage {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw UpdatePackageError.unreadable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw UpdatePackageError.notRegularFile }
        let artifact = release.manifest.artifact
        guard Int(info.st_size) == artifact.size else { throw UpdatePackageError.wrongSize }
        var hash = SHA256()
        var offset = 0
        while offset < artifact.size {
            let part = try bytes(fd, offset, min(1024 * 1024, artifact.size - offset))
            hash.update(data: Data(part))
            offset += part.count
        }
        guard updateHex(hash.finalize()) == artifact.sha256 else { throw UpdatePackageError.wrongHash }
        return try UpdatePackage(files: archive(fd, size: artifact.size))
    }

    private static func bytes(_ fd: Int32, _ offset: Int, _ count: Int) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let read = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + done, count - done, off_t(offset + done)) }
            if read < 0, errno == EINTR { continue }
            guard read > 0 else { throw UpdatePackageError.unreadable }
            done += read
        }
        return buffer
    }

    private struct Entry {
        let name: [UInt8]
        let flags, method, crc, packed, size, offset: Int
    }

    // Accepts one plain archive layout only: no archive features that two
    // unpackers could read differently, and no bytes that belong to no entry.
    private static func archive(_ fd: Int32, size: Int) throws -> Set<String> {
        func bad(_ what: String) -> UpdatePackageError { .malformedArchive(what) }
        func number(_ data: ArraySlice<UInt8>, _ at: Int, _ width: Int) -> Int {
            (0..<width).reduce(0) { $0 | Int(data[data.startIndex + at + $1]) << (8 * $1) }
        }
        guard size >= 22 else { throw bad("too short") }
        let end = try bytes(fd, size - 22, 22)[...]
        guard number(end, 0, 4) == 0x0605_4B50, number(end, 20, 2) == 0 else { throw bad("end record") }
        let count = number(end, 10, 2), length = number(end, 12, 4), start = number(end, 16, 4)
        guard number(end, 4, 4) == 0, number(end, 8, 2) == count, (1...maxEntries).contains(count) else { throw bad("entry count") }
        guard start + length == size - 22, length >= 46 * count else { throw bad("directory bounds") }

        let directory = try bytes(fd, start, length)
        var entries: [Entry] = []
        var seen = Set<String>(), folders = Set<String>(), files = Set<String>()
        var root: String?
        var at = 0, expanded = 0
        for _ in 0..<count {
            guard at + 46 <= length else { throw bad("directory entry") }
            let record = directory[at...]
            guard number(record, 0, 4) == 0x0201_4B50 else { throw bad("directory entry") }
            let nameLength = number(record, 28, 2), extraLength = number(record, 30, 2), commentLength = number(record, 32, 2)
            let next = at + 46 + nameLength + extraLength + commentLength
            guard next <= length else { throw bad("directory entry") }
            let entry = Entry(name: Array(directory[(at + 46)..<(at + 46 + nameLength)]),
                              flags: number(record, 8, 2), method: number(record, 10, 2), crc: number(record, 16, 4),
                              packed: number(record, 20, 4), size: number(record, 24, 4), offset: number(record, 42, 4))
            // Compression hints, sizes after the data, and UTF-8 names.
            guard entry.flags & ~0b1000_0000_1110 == 0 else { throw bad("entry flags") }
            guard entry.method == 8 || (entry.method == 0 && entry.packed == entry.size) else { throw bad("compression") }
            guard number(record, 34, 2) == 0 else { throw bad("split archive") }
            expanded += entry.size
            guard expanded <= maxExpandedBytes else { throw bad("expanded size") }
            // 0x0001 replaces the sizes and 0x7075 replaces the name.
            var extra = at + 46 + nameLength
            let extraEnd = extra + extraLength
            while extra < extraEnd {
                guard extra + 4 <= extraEnd else { throw bad("extra field") }
                guard ![0x0001, 0x7075].contains(number(directory[extra...], 0, 2)) else { throw bad("extra field") }
                extra += 4 + number(directory[extra...], 2, 2)
            }
            guard extra == extraEnd else { throw bad("extra field") }

            guard let text = String(bytes: entry.name, encoding: .utf8), Array(text.utf8) == entry.name else {
                throw UpdatePackageError.unsafeEntry("name")
            }
            let isFolder = text.hasSuffix("/")
            let parts = (isFolder ? String(text.dropLast()) : text).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.allSatisfy(isSafe) else { throw UpdatePackageError.unsafeEntry("path") }
            // The file system ignores case and accent form. Swift strings already
            // compare equal in any accent form.
            let keys = parts.indices.map { parts[...$0].joined(separator: "/").lowercased() }
            guard seen.insert(keys.last!).inserted else { throw UpdatePackageError.unsafeEntry("repeated path") }
            folders.formUnion(keys.dropLast())
            if isFolder {
                folders.insert(keys.last!)
                guard entry.size == 0 else { throw bad("folder with data") }
            } else {
                files.insert(keys.last!)
            }
            if [3, 19].contains(number(record, 5, 1)) {
                let mode = number(record, 40, 2)
                guard [0, isFolder ? 0o040000 : 0o100000].contains(mode & 0o170000), mode & 0o7000 == 0 else {
                    throw UpdatePackageError.unsafeEntry("file type")
                }
            }

            guard parts[0] == "Payload" else { throw UpdatePackageError.wrongLayout("outside Payload") }
            if parts.count > 1 {
                guard parts[1].hasSuffix(".app"), parts[1].count > 4, root == nil || root == parts[1],
                      parts.count > 2 || isFolder else { throw UpdatePackageError.wrongLayout("one app expected") }
                root = parts[1]
            } else if !isFolder {
                throw UpdatePackageError.wrongLayout("one app expected")
            }
            entries.append(entry)
            at = next
        }
        guard at == length else { throw bad("directory bounds") }
        guard let root else { throw UpdatePackageError.wrongLayout("one app expected") }
        guard files.isDisjoint(with: folders) else { throw UpdatePackageError.unsafeEntry("file used as a folder") }

        // Entries follow each other without gaps or overlap, and say the same
        // thing in both places.
        var position = 0
        for entry in entries.sorted(by: { $0.offset < $1.offset }) {
            guard entry.offset == position, position + 30 <= start else { throw bad("entry position") }
            let local = try bytes(fd, position, 30)[...]
            let nameLength = number(local, 26, 2), hasTrailer = entry.flags & 8 != 0
            let data = position + 30 + nameLength + number(local, 28, 2)
            guard number(local, 0, 4) == 0x0403_4B50, number(local, 6, 2) == entry.flags, number(local, 8, 2) == entry.method,
                  nameLength == entry.name.count, data + entry.packed <= start,
                  try bytes(fd, position + 30, nameLength) == entry.name else { throw bad("local header") }
            let values = [entry.crc, entry.packed, entry.size]
            let localValues = [14, 18, 22].map { number(local, $0, 4) }
            guard localValues == values || (hasTrailer && localValues == [0, 0, 0]) else { throw bad("local header") }
            position = data + entry.packed
            if hasTrailer {
                guard position + 12 <= start else { throw bad("data trailer") }
                let trailer = try bytes(fd, position, min(16, start - position))[...]
                if trailer.count == 16, number(trailer, 0, 4) == 0x0807_4B50, [4, 8, 12].map({ number(trailer, $0, 4) }) == values {
                    position += 16
                } else if [0, 4, 8].map({ number(trailer, $0, 4) }) == values {
                    position += 12
                } else { throw bad("data trailer") }
            }
        }
        guard position == start else { throw bad("unused bytes") }

        let prefix = "Payload/\(root)/"
        return Set(files.map { String($0.dropFirst(prefix.count)) })
    }

    // The bundles inside are exactly the ones the release lists. `info` reads
    // an Info.plist after the package was unpacked.
    func checkLayout(_ manifest: UpdateManifest, info: (String) throws -> BundleInfo) throws {
        var found = Set<String>()
        for file in files {
            let parts = file.split(separator: "/")
            for index in parts.indices.dropLast() where parts[index].hasSuffix(".appex") || parts[index].hasSuffix(".app") {
                found.insert(parts[...index].joined(separator: "/"))
            }
        }
        let expected = Set(manifest.bundles.filter { $0.role != .host }.map { $0.path.lowercased() })
        guard found.subtracting(expected).isEmpty else { throw UpdatePackageError.wrongLayout("unlisted extension") }
        let hasStore = files.contains { $0.hasPrefix(Self.storePath.lowercased() + "/") }
        guard hasStore == (manifest.variant == .primary) else { throw UpdatePackageError.wrongLayout("signing store") }
        for bundle in manifest.bundles {
            let path = bundle.path.isEmpty ? "Info.plist" : bundle.path + "/Info.plist"
            guard files.contains(path.lowercased()) else { throw UpdatePackageError.wrongLayout("missing bundle") }
            let actual = try info(path)
            guard actual.identifier == bundle.identifier else { throw UpdatePackageError.wrongLayout("bundle identifier") }
            // The widget comes from the store and has a version of its own.
            guard bundle.role != .host || (actual.version == manifest.version && actual.build == manifest.build) else {
                throw UpdatePackageError.wrongLayout("version")
            }
        }
    }
}
