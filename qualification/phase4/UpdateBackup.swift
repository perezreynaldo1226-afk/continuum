import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#endif

// A copy of the user's app data, made on the same device before an update, and
// a restore that ends with either all of the old data or all of the restored
// data, even if it is stopped halfway. It is not an export: it is not
// encrypted and must stay in the app's own storage.

enum UpdateBackupError: Error, Equatable {
    case inUse, notEnoughSpace, unreadable(String), changedWhileCopying(String), damaged(String)
    case unsupportedSchema, differentIdentity, newerData, wrongStep, busy
}

struct UpdateBackup: Codable, Equatable {
    // A folder to copy. Listed by name on purpose: settings, certificates,
    // pairing files and account data are never part of a list like this.
    struct Source {
        let name: String
        let url: URL
    }

    struct Item: Codable, Equatable {
        enum Kind: String, Codable { case file, folder, link }
        // Starts with the source name.
        let path: String
        let kind: Kind
        let size: Int
        // Of the file, or of the link's target.
        let sha256: String
        let mode: Int
    }

    let schema: Int
    let id: UUID
    let createdAt: Date
    // The app that owns the data. It only goes back to the same one.
    let team: String
    let hostIdentifier: String
    let sequence: Int
    let sources: [String]
    let items: [Item]
    // Left out, so the user can be told: secrets, and things that are not files.
    let skipped: [String]

    static let maxListBytes = 64 * 1024 * 1024
    static let spareBytes = 64 * 1024 * 1024
    private static let list = "backup.json", data = "data"

    // A second guard in case a guest folder holds a copy of one of these.
    static func isSecret(_ name: String) -> Bool {
        let name = name.lowercased()
        return name.hasSuffix(".p12") || name.hasSuffix(".mobiledevicepairing") || name.hasSuffix(".mobileprovision")
            || (name.hasPrefix("pairingfile") && name.hasSuffix(".plist"))
    }

    // MARK: Create

    // `isClosed` is asked before and after: data of an open app is not consistent.
    static func create(_ sources: [Source], in folder: URL, team: String, hostIdentifier: String, sequence: Int, now: Date,
                       available: Int, isClosed: () throws -> Bool) throws -> UpdateBackup {
        guard try isClosed() else { throw UpdateBackupError.inUse }
        guard Set(sources.map { $0.name.lowercased() }).count == sources.count,
              sources.allSatisfy({ UpdatePackage.isSafe($0.name) }) else { throw UpdateBackupError.unreadable("sources") }

        var items: [Item] = [], skipped: [String] = [], origins: [String: URL] = [:]
        for source in sources {
            try walk(source.url, source.name, root: source.name, &items, &skipped, &origins)
        }
        let total = items.reduce(0) { $0 + $1.size }
        guard total <= available - spareBytes else { throw UpdateBackupError.notEnoughSpace }

        guard mkdir(folder.path, 0o700) == 0 else { throw UpdateBackupError.unreadable("backup folder") }
        do {
            let target = folder.appendingPathComponent(data)
            try makeFolder(target, mode: 0o700)
            for (index, item) in items.enumerated() {
                let copy = target.appendingPathComponent(item.path), origin = origins[item.path]!
                switch item.kind {
                case .folder: try makeFolder(copy, mode: 0o700)
                case .link: try copyLink(origin, copy, item)
                case .file:
                    let hash = try copyFile(origin, copy, item.path, mode: 0o600, expected: item.size)
                    items[index] = Item(path: item.path, kind: .file, size: item.size, sha256: hash, mode: item.mode)
                }
            }
            guard try isClosed() else { throw UpdateBackupError.inUse }
            let result = UpdateBackup(schema: 1, id: UUID(), createdAt: now, team: team, hostIdentifier: hostIdentifier, sequence: sequence,
                                      sources: sources.map(\.name), items: items, skipped: skipped)
            let bytes = try JSONEncoder().encode(result)
            guard bytes.count <= maxListBytes else { throw UpdateBackupError.unreadable("backup list") }
            try flushFolders(items, in: target)
            // Written last. A folder without a list is not a backup.
            try UpdateFile.write(bytes, to: folder.appendingPathComponent(list))
            return result
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private static func walk(_ url: URL, _ path: String, root: String, _ items: inout [Item], _ skipped: inout [String],
                             _ origins: inout [String: URL]) throws {
        var info = stat()
        errno = 0
        if lstat(url.path, &info) != 0 {
            // A source that does not exist has no data. Anything else is an error.
            if errno == ENOENT, path == root { return }
            throw UpdateBackupError.unreadable(path)
        }
        let mode = Int(info.st_mode) & 0o777
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { throw UpdateBackupError.unreadable(path) }
            // A source folder itself must stay writable, or it cannot be moved.
            items.append(Item(path: path, kind: .folder, size: 0, sha256: "", mode: path == root ? mode | 0o700 : mode))
            origins[path] = url
            for name in names.sorted() {
                let inner = path + "/" + name
                if isSecret(name) { skipped.append(inner) } else {
                    try walk(url.appendingPathComponent(name), inner, root: root, &items, &skipped, &origins)
                }
            }
        case S_IFREG where path != root:
            items.append(Item(path: path, kind: .file, size: Int(info.st_size), sha256: "", mode: mode))
            origins[path] = url
        case S_IFLNK where path != root:
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path), staysInside(target, from: path) else {
                skipped.append(path)
                return
            }
            items.append(Item(path: path, kind: .link, size: 0, sha256: updateHex(SHA256.hash(data: Data(target.utf8))), mode: 0))
            origins[path] = url
        default:
            guard path != root else { throw UpdateBackupError.unreadable(path) }
            skipped.append(path)
        }
    }

    // A link may only lead to somewhere in the same source.
    static func staysInside(_ target: String, from path: String) -> Bool {
        guard !target.isEmpty, !target.hasPrefix("/") else { return false }
        var depth = path.split(separator: "/").count - 2
        for part in target.split(separator: "/") where part != "." {
            depth += part == ".." ? -1 : 1
            if depth < 0 { return false }
        }
        return true
    }

    // MARK: Check

    // Reads everything back. Nothing may be missing, added or different.
    static func verify(_ folder: URL) throws -> (backup: UpdateBackup, receipt: BackupReceipt) {
        guard let bytes = try? UpdateFile.read(folder.appendingPathComponent(list), maxBytes: maxListBytes) else { throw UpdateBackupError.damaged("list") }
        struct Version: Codable { let schema: Int }
        guard let version = try? JSONDecoder().decode(Version.self, from: bytes) else { throw UpdateBackupError.damaged("list") }
        guard version.schema == 1 else { throw UpdateBackupError.unsupportedSchema }
        guard let backup = try? JSONDecoder().decode(UpdateBackup.self, from: bytes), backup.hasSafePaths else { throw UpdateBackupError.damaged("list") }
        try backup.check(in: folder.appendingPathComponent(data), restored: false)
        return (backup, BackupReceipt(id: backup.id, verified: true))
    }

    private var hasSafePaths: Bool {
        var folders = Set<String>(), seen = Set<String>()
        guard sources.allSatisfy(UpdatePackage.isSafe), Set(sources.map { $0.lowercased() }).count == sources.count else { return false }
        for item in items {
            let parts = item.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard seen.insert(item.path).inserted, item.size >= 0, (0...0o777).contains(item.mode), sources.contains(parts[0]),
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return false }
            // Parents come first and are folders, so nothing is written through a link.
            if parts.count > 1 {
                guard folders.contains(parts.dropLast().joined(separator: "/")) else { return false }
            } else if item.kind != .folder { return false }
            if item.kind == .folder { folders.insert(item.path) }
        }
        return true
    }

    fileprivate func check(in root: URL, restored: Bool) throws {
        var found: [String: Item] = [:], other: [String] = [], origins: [String: URL] = [:], listed: [Item] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names { try Self.walk(root.appendingPathComponent(name), name, root: name, &listed, &other, &origins) }
        guard other.isEmpty else { throw UpdateBackupError.damaged(other[0]) }
        for item in listed { found[item.path] = item }
        for item in items {
            guard let actual = found.removeValue(forKey: item.path), actual.kind == item.kind, actual.size == item.size else {
                throw UpdateBackupError.damaged(item.path)
            }
            if restored, item.kind != .link, actual.mode != item.mode { throw UpdateBackupError.damaged(item.path) }
            let hash = item.kind == .file ? try Self.copyFile(root.appendingPathComponent(item.path), nil, item.path, mode: 0, expected: item.size) : actual.sha256
            guard hash == item.sha256 else { throw UpdateBackupError.damaged(item.path) }
        }
        if let extra = found.keys.sorted().first { throw UpdateBackupError.damaged(extra) }
    }

    // Copies the checked data into a new folder.
    fileprivate func unpack(from folder: URL, to target: URL) throws {
        let origin = folder.appendingPathComponent(Self.data)
        try Self.makeFolder(target, mode: 0o700)
        for item in items {
            let from = origin.appendingPathComponent(item.path), to = target.appendingPathComponent(item.path)
            switch item.kind {
            case .folder: try Self.makeFolder(to, mode: 0o700)
            case .link: try Self.copyLink(from, to, item)
            case .file:
                let hash = try Self.copyFile(from, to, item.path, mode: item.mode, expected: item.size)
                guard hash == item.sha256 else { throw UpdateBackupError.damaged(item.path) }
            }
        }
        // Last, because a folder may not allow writing.
        for item in items.reversed() where item.kind == .folder {
            guard chmod(target.appendingPathComponent(item.path).path, mode_t(item.mode)) == 0 else { throw UpdateBackupError.unreadable(item.path) }
        }
        try check(in: target, restored: true)
        try Self.flushFolders(items, in: target)
    }

    // MARK: Files

    private static func makeFolder(_ url: URL, mode: mode_t) throws {
        guard mkdir(url.path, mode) == 0 else { throw UpdateBackupError.unreadable(url.lastPathComponent) }
    }

    private static func flushFolders(_ items: [Item], in root: URL) throws {
        for path in items.filter({ $0.kind == .folder }).map(\.path).reversed() { try UpdateFile.flushFolder(root.appendingPathComponent(path)) }
        try UpdateFile.flushFolder(root)
    }

    private static func copyLink(_ from: URL, _ to: URL, _ item: Item) throws {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: from.path),
              updateHex(SHA256.hash(data: Data(target.utf8))) == item.sha256 else { throw UpdateBackupError.changedWhileCopying(item.path) }
        guard symlink(target, to.path) == 0 else { throw UpdateBackupError.unreadable(item.path) }
    }

    // Copies and hashes the same bytes. Without a target it only hashes.
    private static func copyFile(_ from: URL, _ to: URL?, _ name: String, mode: Int, expected: Int) throws -> String {
        let input = open(from.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw UpdateBackupError.unreadable(name) }
        defer { close(input) }
        var before = stat(), after = stat()
        guard fstat(input, &before) == 0, before.st_mode & S_IFMT == S_IFREG else { throw UpdateBackupError.unreadable(name) }
        var output: Int32 = -1
        if let to {
            output = open(to.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw UpdateBackupError.unreadable(name) }
        }
        defer { if output >= 0 { close(output) } }
        var hash = SHA256(), total = 0
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            let count = read(input, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw UpdateBackupError.unreadable(name) }
            if count == 0 { break }
            total += count
            guard total <= expected else { throw UpdateBackupError.changedWhileCopying(name) }
            let part = Data(buffer[..<count])
            hash.update(data: part)
            if output >= 0 {
                guard UpdateFile.writeAll(output, part) else { throw UpdateBackupError.notEnoughSpace }
            }
        }
        guard total == expected, fstat(input, &after) == 0, UpdateFile.version(before) == UpdateFile.version(after) else {
            throw UpdateBackupError.changedWhileCopying(name)
        }
        if output >= 0 {
            guard fchmod(output, mode_t(mode)) == 0, UpdateFile.flush(output) else { throw UpdateBackupError.unreadable(name) }
        }
        return updateHex(hash.finalize())
    }
}

// Puts a backup in place of the current data. The current data is moved aside
// first and stays there until `finish`, so a restore can be undone.
final class UpdateRestore {
    enum Phase: String, Codable { case replacing, replaced, undoing, undone }

    private struct Record: Codable {
        var schema = 1
        let backup: UUID
        let names: [String]
        // Sources that had data before the restore.
        let existing: Set<String>
        var phase: Phase
    }

    private let folder: URL
    private let live: [String: URL]
    private let lock: Int32
    private let step: (String) -> Void
    private var record: Record?

    var phase: Phase? { record?.phase }

    // `folder` must be on the same volume as the data. `step` lets a test stop
    // the process at a known point.
    init(folder: URL, live: [String: URL], step: @escaping (String) -> Void = { _ in }) throws {
        let fd = open(folder.appendingPathComponent("restore.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw UpdateBackupError.unreadable("restore folder") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw UpdateBackupError.busy
        }
        var info = stat()
        errno = 0
        let url = folder.appendingPathComponent("restore.json")
        if lstat(url.path, &info) == 0 {
            guard let bytes = try? UpdateFile.read(url, maxBytes: 256 * 1024), let saved = try? JSONDecoder().decode(Record.self, from: bytes),
                  saved.schema == 1, Set(saved.names).isSubset(of: live.keys) else {
                close(fd)
                throw UpdateBackupError.damaged("restore record")
            }
            record = saved
        } else if errno != ENOENT {
            close(fd)
            throw UpdateBackupError.unreadable("restore record")
        }
        lock = fd
        self.folder = folder
        self.live = live
        self.step = step
    }

    deinit { close(lock) }

    private func place(_ kind: String, _ name: String = "") -> URL {
        let url = folder.appendingPathComponent(kind)
        return name.isEmpty ? url : url.appendingPathComponent(name)
    }

    private func save(_ next: Record) throws {
        try UpdateFile.write(JSONEncoder().encode(next), to: place("restore.json")) { record = next }
        step("saved \(next.phase.rawValue)")
    }

    private func exists(_ url: URL) throws -> Bool {
        var info = stat()
        errno = 0
        if lstat(url.path, &info) == 0 { return true }
        guard errno == ENOENT else { throw UpdateBackupError.unreadable(url.lastPathComponent) }
        return false
    }

    // Refuses instead of replacing anything that is already there.
    private func move(_ from: URL, _ to: URL) throws {
        guard try !exists(to), rename(from.path, to.path) == 0 else { throw UpdateBackupError.unreadable(from.lastPathComponent) }
        try UpdateFile.flushFolder(to.deletingLastPathComponent())
        try UpdateFile.flushFolder(from.deletingLastPathComponent())
        step("moved \(from.lastPathComponent)")
    }

    // The caller keeps every app closed until this returns.
    func start(_ backupFolder: URL, team: String, hostIdentifier: String, sequence: Int, available: Int, isClosed: () throws -> Bool) throws {
        guard record == nil else { throw UpdateBackupError.wrongStep }
        let (backup, _) = try UpdateBackup.verify(backupFolder)
        guard backup.team == team, backup.hostIdentifier == hostIdentifier else { throw UpdateBackupError.differentIdentity }
        // An older app may not understand data written by a newer one.
        guard backup.sequence <= sequence else { throw UpdateBackupError.newerData }
        guard Set(backup.sources).isSubset(of: live.keys) else { throw UpdateBackupError.wrongStep }
        guard backup.items.reduce(0, { $0 + $1.size }) <= available - UpdateBackup.spareBytes else { throw UpdateBackupError.notEnoughSpace }

        // Without a record nothing was replaced yet, so these are leftovers.
        try clear()
        try backup.unpack(from: backupFolder, to: place("new"))
        step("unpacked")
        for kind in ["old", "discarded"] {
            guard mkdir(place(kind).path, 0o700) == 0 else { throw UpdateBackupError.unreadable(kind) }
        }
        try UpdateFile.flushFolder(folder)
        guard try isClosed() else { throw UpdateBackupError.inUse }
        let existing = try Set(backup.sources.filter { try exists(live[$0]!) })
        try save(Record(backup: backup.id, names: backup.sources, existing: existing, phase: .replacing))
        try resume()
    }

    // Finishes whatever was interrupted. Safe to call at any time, and must be
    // called before any app opens.
    func resume() throws {
        guard let record else { return try clear() }
        switch record.phase {
        case .replacing:
            for name in record.names {
                let current = live[name]!, new = place("new", name), old = place("old", name)
                if record.existing.contains(name), try !exists(old) { try move(current, old) }
                if try exists(new) { try move(new, current) }
            }
            try change(.replaced)
        case .undoing:
            for name in record.names {
                let current = live[name]!, old = place("old", name), discarded = place("discarded", name)
                let isBack = try record.existing.contains(name) && !exists(old)
                if try !isBack && exists(current) && !exists(discarded) { try move(current, discarded) }
                if try exists(old) { try move(old, current) }
            }
            try change(.undone)
        case .replaced, .undone: break
        }
    }

    private func change(_ phase: Phase) throws {
        guard var next = record else { throw UpdateBackupError.wrongStep }
        next.phase = phase
        try save(next)
    }

    // Brings back the data from before the restore.
    func undo(isClosed: () throws -> Bool) throws {
        guard record?.phase == .replaced else { throw UpdateBackupError.wrongStep }
        guard try isClosed() else { throw UpdateBackupError.inUse }
        try change(.undoing)
        try resume()
    }

    // Only after the user or the app has confirmed the result. The other copy is deleted.
    func finish() throws {
        guard let phase = record?.phase, phase == .replaced || phase == .undone else { throw UpdateBackupError.wrongStep }
        // Without a record, the next start or resume clears what is left.
        guard unlink(place("restore.json").path) == 0 else { throw UpdateBackupError.unreadable("restore record") }
        record = nil
        step("finished")
        try clear()
    }

    private func clear() throws {
        // The record must be gone for good before the copies are.
        try UpdateFile.flushFolder(folder)
        for kind in ["new", "old", "discarded"] where try exists(place(kind)) {
            // The content of a read-only folder can only be deleted once it is writable.
            for path in FileManager.default.enumerator(atPath: place(kind).path) ?? .init() {
                let url = place(kind, path as? String ?? "")
                var info = stat()
                if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { chmod(url.path, 0o700) }
            }
            do { try FileManager.default.removeItem(at: place(kind)) } catch { throw UpdateBackupError.unreadable(kind) }
        }
    }
}
