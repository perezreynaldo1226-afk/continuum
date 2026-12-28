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
    case unexpected(String), unsupportedSchema, differentIdentity, newerData, wrongStep, busy
}

// Names one exact backup: the copy of the app it belongs to, and its content.
struct BackupReceipt: Codable, Equatable {
    let id: UUID
    let owner: CopyIdentity
    // Of the list, which holds the hash of everything else.
    let digest: String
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
        let sha256: String
        let mode: Int
        // Of a link.
        var target: String?
    }

    let schema: Int
    let id: UUID
    let createdAt: Date
    // The copy of the app that has this data. It only goes back to the same app.
    let owner: CopyIdentity
    let sources: [String]
    let items: [Item]
    // Left out, so the user can be told: secrets, and things that are not files.
    let skipped: [String]

    static let maxListBytes = 64 * 1024 * 1024
    static let spareBytes = 64 * 1024 * 1024
    fileprivate static let list = "backup.json"
    private static let data = "data"

    // A second guard in case a guest folder holds a copy of one of these.
    static func isSecret(_ name: String) -> Bool {
        let name = name.lowercased()
        return name.hasSuffix(".p12") || name.hasSuffix(".mobiledevicepairing") || name.hasSuffix(".mobileprovision")
            || (name.hasPrefix("pairingfile") && name.hasSuffix(".plist"))
    }

    // MARK: Create

    // `isClosed` is asked before and after: data of an open app is not consistent.
    static func create(_ sources: [Source], in folder: URL, owner: CopyIdentity, now: Date, available: Int, isClosed: () throws -> Bool) throws -> UpdateBackup {
        guard try isClosed() else { throw UpdateBackupError.inUse }
        guard Set(sources.map { $0.name.lowercased() }).count == sources.count,
              sources.allSatisfy({ UpdatePackage.isSafe($0.name) }) else { throw UpdateBackupError.unreadable("sources") }

        guard UpdateFile.isRealFolder(folder.deletingLastPathComponent()) else { throw UpdateBackupError.unreadable("backup folder") }

        var items: [Item] = [], skipped: [String] = [], origins: [String: URL] = [:]
        for source in sources {
            guard UpdateFile.isRealFolder(source.url.deletingLastPathComponent()) else { throw UpdateBackupError.unreadable(source.name) }
            try walk(source.url, source.name, root: source.name, &items, &skipped, &origins)
        }
        let links = Set(items.filter { $0.kind == .link }.map(\.path))
        skipped += items.filter { !$0.isSafeLink(links) }.map(\.path)
        items.removeAll { !$0.isSafeLink(links) }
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
            let result = UpdateBackup(schema: 1, id: UUID(), createdAt: now, owner: owner, sources: sources.map(\.name), items: items, skipped: skipped)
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
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else { throw UpdateBackupError.unreadable(path) }
            items.append(Item(path: path, kind: .link, size: 0, sha256: "", mode: 0, target: target))
            origins[path] = url
        default:
            guard path != root else { throw UpdateBackupError.unreadable(path) }
            skipped.append(path)
        }
    }

    // MARK: Check

    // Reads everything back. Nothing may be missing, added or different.
    static func verify(_ folder: URL) throws -> (backup: UpdateBackup, receipt: BackupReceipt) {
        let content = folder.appendingPathComponent(data)
        guard UpdateFile.isRealFolder(content) else { throw UpdateBackupError.damaged("backup folder") }
        guard let bytes = try? UpdateFile.read(folder.appendingPathComponent(list), maxBytes: maxListBytes) else { throw UpdateBackupError.damaged("list") }
        let backup = try decode(bytes)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: content.path) else { throw UpdateBackupError.damaged("backup folder") }
        if let extra = names.sorted().first(where: { !backup.sources.contains($0) }) { throw UpdateBackupError.damaged(extra) }
        try backup.check(Dictionary(uniqueKeysWithValues: backup.sources.map { ($0, content.appendingPathComponent($0)) }), restored: false)
        return (backup, BackupReceipt(id: backup.id, owner: backup.owner, digest: updateHex(SHA256.hash(data: bytes))))
    }

    fileprivate static func decode(_ bytes: Data) throws -> UpdateBackup {
        struct Version: Codable { let schema: Int }
        guard let version = try? JSONDecoder().decode(Version.self, from: bytes) else { throw UpdateBackupError.damaged("list") }
        guard version.schema == 1 else { throw UpdateBackupError.unsupportedSchema }
        guard let backup = try? JSONDecoder().decode(UpdateBackup.self, from: bytes), backup.hasSafePaths else { throw UpdateBackupError.damaged("list") }
        return backup
    }

    private var hasSafePaths: Bool {
        var folders = Set<String>(), seen = Set<String>()
        let links = Set(items.filter { $0.kind == .link }.map(\.path))
        guard sources.allSatisfy(UpdatePackage.isSafe), Set(sources.map { $0.lowercased() }).count == sources.count else { return false }
        for item in items {
            let parts = item.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard seen.insert(item.path).inserted, item.size >= 0, (0...0o777).contains(item.mode), (item.kind == .link) == (item.target != nil), item.isSafeLink(links), sources.contains(parts[0]),
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return false }
            // Parents come first and are folders, so nothing is written through a link.
            if parts.count > 1 {
                guard folders.contains(parts.dropLast().joined(separator: "/")) else { return false }
            } else if item.kind != .folder { return false }
            if item.kind == .folder { folders.insert(item.path) }
        }
        return true
    }

    // `places` says where each source is now.
    fileprivate func check(_ places: [String: URL], restored: Bool) throws {
        var found: [String: Item] = [:], other: [String] = [], origins: [String: URL] = [:], listed: [Item] = []
        for name in sources { try Self.walk(places[name]!, name, root: name, &listed, &other, &origins) }
        guard other.isEmpty else { throw UpdateBackupError.damaged(other[0]) }
        for item in listed { found[item.path] = item }
        for item in items {
            guard let actual = found.removeValue(forKey: item.path), actual.kind == item.kind, actual.size == item.size,
                  actual.target.map({ Array($0.utf8) }) == item.target.map({ Array($0.utf8) }) else {
                throw UpdateBackupError.damaged(item.path)
            }
            if restored, item.kind != .link, actual.mode != item.mode { throw UpdateBackupError.damaged(item.path) }
            let hash = item.kind == .file ? try Self.copyFile(origins[item.path]!, nil, item.path, mode: 0, expected: item.size) : ""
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
        try check(Dictionary(uniqueKeysWithValues: sources.map { ($0, target.appendingPathComponent($0)) }), restored: true)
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
              target == item.target else { throw UpdateBackupError.changedWhileCopying(item.path) }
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

private extension UpdateBackup.Item {
    // A link may only lead to somewhere in the same source, and not by way of
    // another link, because ".." after a link leads out of where that link
    // points to. Its last step may be a link: that one is checked as well.
    func isSafeLink(_ links: Set<String>) -> Bool {
        guard let target else { return true }
        guard !target.isEmpty, !target.hasPrefix("/") else { return false }
        var place = path.split(separator: "/").dropLast().map(String.init)
        let steps = target.split(separator: "/")
        for (index, step) in steps.enumerated() where step != "." {
            if step == ".." {
                guard place.count > 1 else { return false }
                place.removeLast()
            } else {
                place.append(String(step))
                if index < steps.count - 1, links.contains(place.joined(separator: "/")) { return false }
            }
        }
        return true
    }
}

// Puts a backup in place of the current data. The current data is moved aside
// first and stays there until `finish`, so a restore can be undone.
final class UpdateRestore {
    enum Phase: String, Codable { case replacing, replaced, undoing, undone, finished }

    // Where one source is during a restore. Folders are recognized by their
    // number on the volume, which moving does not change, never by name alone.
    private struct Source: Codable {
        let name: String
        // The folder that holds the live one.
        let parent: UInt64
        let original: UInt64?
        let restored: UInt64?

        struct State: Equatable { var live, old, new, discarded: UInt64? }

        // Every state there can be, in order: untouched, original moved aside,
        // restored data in place, taken out again, original back.
        var states: [State] {
            [.init(live: original, old: nil, new: restored, discarded: nil), .init(live: nil, old: original, new: restored, discarded: nil),
             .init(live: restored, old: original, new: nil, discarded: nil), .init(live: nil, old: original, new: nil, discarded: restored),
             .init(live: original, old: nil, new: nil, discarded: restored)]
        }
    }
    private static let replaced = 2, undone = 4

    private struct Record: Codable {
        var schema = 1
        let backup: BackupReceipt
        // The list of the backup, to check the result without the backup.
        let list: Data
        let sources: [Source]
        var phase: Phase
    }

    private let folder: URL
    private let live: [String: URL]
    private let lock: Int32
    private let step: (String) -> Void
    private var record: Record?

    var phase: Phase? { record?.phase }
    var backup: BackupReceipt? { record?.backup }

    // `folder` must be on the same volume as the data. `step` lets a test stop
    // the process at a known point.
    init(folder: URL, live: [String: URL], step: @escaping (String) -> Void = { _ in }) throws {
        guard UpdateFile.isRealFolder(folder) else { throw UpdateBackupError.unreadable("restore folder") }
        let fd = open(folder.appendingPathComponent("restore.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw UpdateBackupError.unreadable("restore folder") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw UpdateBackupError.busy
        }
        do { record = try Self.load(folder.appendingPathComponent("restore.json"), live) } catch {
            close(fd)
            throw error
        }
        lock = fd
        self.folder = folder
        self.live = live
        self.step = step
    }

    deinit { close(lock) }

    private static func load(_ url: URL, _ live: [String: URL]) throws -> Record? {
        guard try number(url, anyKind: true) != nil else { return nil }
        guard let bytes = try? UpdateFile.read(url, maxBytes: 2 * UpdateBackup.maxListBytes), let saved = try? JSONDecoder().decode(Record.self, from: bytes),
              saved.schema == 1, updateHex(SHA256.hash(data: saved.list)) == saved.backup.digest,
              Set(saved.sources.map(\.name)).isSubset(of: live.keys) else { throw UpdateBackupError.damaged("restore record") }
        return saved
    }

    private func place(_ kind: String, _ name: String = "") -> URL {
        let url = folder.appendingPathComponent(kind)
        return name.isEmpty ? url : url.appendingPathComponent(name)
    }

    private func save(_ next: Record) throws {
        try UpdateFile.write(JSONEncoder().encode(next), to: place("restore.json")) { record = next }
        step("saved \(next.phase.rawValue)")
    }

    // nil only when nothing is there. An error or a link is never "nothing".
    private static func number(_ url: URL, anyKind: Bool = false) throws -> UInt64? {
        var info = stat()
        errno = 0
        if lstat(url.path, &info) == 0 {
            guard anyKind || info.st_mode & S_IFMT == S_IFDIR else { throw UpdateBackupError.unexpected(url.lastPathComponent) }
            return UInt64(info.st_ino)
        }
        guard errno == ENOENT else { throw UpdateBackupError.unreadable(url.lastPathComponent) }
        return nil
    }

    private func parent(_ name: String) throws -> UInt64 {
        let url = live[name]!.deletingLastPathComponent()
        guard UpdateFile.isRealFolder(url), let number = try Self.number(url) else { throw UpdateBackupError.unreadable(name) }
        return number
    }

    // Where a source is between two states. Anything else is refused, and
    // nothing is moved or deleted.
    private func state(_ source: Source, _ allowed: ClosedRange<Int>) throws -> Int {
        let name = source.name
        let now = try Source.State(live: Self.number(live[name]!), old: Self.number(place("old", name)), new: Self.number(place("new", name)),
                                   discarded: Self.number(place("discarded", name)))
        guard try parent(name) == source.parent, let index = allowed.last(where: { source.states[$0] == now }) else { throw UpdateBackupError.unexpected(name) }
        return index
    }

    // Refuses instead of replacing anything that is already there.
    private func move(_ from: URL, _ to: URL) throws {
        guard try Self.number(to) == nil, rename(from.path, to.path) == 0 else { throw UpdateBackupError.unreadable(from.lastPathComponent) }
        try UpdateFile.flushFolder(to.deletingLastPathComponent())
        try UpdateFile.flushFolder(from.deletingLastPathComponent())
        step("moved \(from.lastPathComponent)")
    }

    // Everything is looked at before the first move.
    private func move(_ record: Record, from first: Int, to last: Int) throws {
        let states = try record.sources.map { try state($0, first...last) }
        for (source, start) in zip(record.sources, states) {
            let current = live[source.name]!, name = source.name
            for index in start..<last {
                switch index {
                case 0: if source.original != nil { try move(current, place("old", name)) }
                case 1: if source.restored != nil { try move(place("new", name), current) }
                case 2: if source.restored != nil { try move(current, place("discarded", name)) }
                default: if source.original != nil { try move(place("old", name), current) }
                }
            }
        }
        for source in record.sources { _ = try state(source, last...last) }
    }

    // The caller keeps every app closed until this returns. `current` is the
    // copy of the app that is installed now.
    func start(_ backupFolder: URL, current: CopyIdentity, available: Int, isClosed: () throws -> Bool) throws {
        guard record == nil else { throw UpdateBackupError.wrongStep }
        let (backup, receipt) = try UpdateBackup.verify(backupFolder)
        guard backup.owner.team == current.team, let host = current.hostIdentifier, backup.owner.hostIdentifier == host else { throw UpdateBackupError.differentIdentity }
        // An older app may not understand data written by a newer one.
        guard backup.owner.sequence <= current.sequence else { throw UpdateBackupError.newerData }
        guard Set(backup.sources).isSubset(of: live.keys) else { throw UpdateBackupError.wrongStep }
        guard backup.items.reduce(0, { $0 + $1.size }) <= available - UpdateBackup.spareBytes else { throw UpdateBackupError.notEnoughSpace }

        try clearUnused()
        try backup.unpack(from: backupFolder, to: place("new"))
        step("unpacked")
        for kind in ["old", "discarded"] {
            guard mkdir(place(kind).path, 0o700) == 0 else { throw UpdateBackupError.unreadable(kind) }
        }
        try UpdateFile.flushFolder(folder)
        let list = try UpdateFile.read(backupFolder.appendingPathComponent(UpdateBackup.list), maxBytes: UpdateBackup.maxListBytes)
        guard updateHex(SHA256.hash(data: list)) == receipt.digest else { throw UpdateBackupError.changedWhileCopying("list") }
        guard try isClosed() else { throw UpdateBackupError.inUse }
        let sources = try backup.sources.map {
            try Source(name: $0, parent: parent($0), original: Self.number(live[$0]!), restored: Self.number(place("new", $0)))
        }
        try save(Record(backup: receipt, list: list, sources: sources, phase: .replacing))
        try resume()
    }

    // Finishes whatever was interrupted. Safe to call at any time, and must be
    // called before any app opens.
    func resume() throws {
        guard let record else { return try clearUnused() }
        switch record.phase {
        case .replacing:
            try move(record, from: 0, to: Self.replaced)
            // Read back where it is now. If this fails, it can still be undone.
            try UpdateBackup.decode(record.list).check(live, restored: true)
            try change(.replaced)
        case .undoing:
            try move(record, from: Self.replaced, to: Self.undone)
            try change(.undone)
        case .finished: try clear()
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
        guard let record, record.phase == .replaced || record.phase == .replacing else { throw UpdateBackupError.wrongStep }
        guard try isClosed() else { throw UpdateBackupError.inUse }
        for source in record.sources { _ = try state(source, Self.replaced...Self.replaced) }
        try change(.undoing)
        try resume()
    }

    // Only after the user or the app has confirmed the result. The other copy
    // is deleted, but only if everything is exactly where it belongs.
    func finish() throws {
        guard let record, record.phase == .replaced || record.phase == .undone else { throw UpdateBackupError.wrongStep }
        let last = record.phase == .replaced ? Self.replaced : Self.undone
        for source in record.sources { _ = try state(source, last...last) }
        try change(.finished)
        try clear()
    }

    // The record goes last, so that copies without a record are never deleted.
    private func clear() throws {
        for kind in ["new", "old", "discarded"] { try delete(kind) }
        try UpdateFile.flushFolder(folder)
        guard unlink(place("restore.json").path) == 0 else { throw UpdateBackupError.unreadable("restore record") }
        record = nil
        try UpdateFile.flushFolder(folder)
        step("cleared")
    }

    // Without a record nothing was replaced, so only an unpacked copy can be
    // left. User data in the other folders means that the record was lost.
    private func clearUnused() throws {
        for kind in ["old", "discarded"] where try Self.number(place(kind)) != nil {
            guard rmdir(place(kind).path) == 0 else { throw UpdateBackupError.unexpected(kind) }
        }
        try delete("new")
    }

    private func delete(_ kind: String) throws {
        guard try Self.number(place(kind)) != nil else { return }
        // The content of a read-only folder can only be deleted once it is writable.
        for path in FileManager.default.enumerator(atPath: place(kind).path) ?? .init() {
            let url = place(kind, path as? String ?? "")
            var info = stat()
            if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { chmod(url.path, 0o700) }
        }
        do { try FileManager.default.removeItem(at: place(kind)) } catch { throw UpdateBackupError.unreadable(kind) }
    }
}
