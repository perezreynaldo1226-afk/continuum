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
    case unexpected(String), emptied(String), unsupportedSchema, differentIdentity, newerData, wrongStep, busy
    // Data is missing. No app may open until `startOver` has put a backup in place.
    case needsBackup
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
        enum Kind: String, Codable { case file, folder }
        // Starts with the source name.
        let path: String
        let kind: Kind
        let size: Int
        let sha256: String
        let mode: Int
    }

    let schema: Int
    let id: UUID
    let createdAt: Date
    // The copy of the app that has this data. It only goes back to the same app.
    let owner: CopyIdentity
    let sources: [String]
    let items: [Item]
    // Left out, so the user can be told: secrets, links, and things that are not files.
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
    // `opened` lets a test change a file while it is copied.
    static func create(_ sources: [Source], in folder: URL, owner: CopyIdentity, now: Date, available: Int, opened: (String) throws -> Void = { _ in },
                       isClosed: () throws -> Bool) throws -> UpdateBackup {
        guard try isClosed() else { throw UpdateBackupError.inUse }
        guard Set(sources.map { $0.name.lowercased() }).count == sources.count,
              sources.allSatisfy({ UpdatePackage.isSafe($0.name) }) else { throw UpdateBackupError.unreadable("sources") }

        guard UpdateFile.isRealFolder(folder.deletingLastPathComponent()) else { throw UpdateBackupError.unreadable("backup folder") }

        var items: [Item] = [], skipped: [String] = [], origins: [String: URL] = [:]
        for source in sources {
            guard UpdateFile.isRealFolder(source.url.deletingLastPathComponent()) else { throw UpdateBackupError.unreadable(source.name) }
            try walk(source.url, source.name, root: source.name, &items, &skipped, &origins)
        }
        let total = items.reduce(0) { $0 + $1.size }
        guard total <= available - spareBytes else { throw UpdateBackupError.notEnoughSpace }

        guard mkdir(folder.path, 0o700) == 0 else { throw UpdateBackupError.unreadable("backup folder") }
        do {
            let target = folder.appendingPathComponent(data)
            try makeFolder(target, mode: 0o700)
            for (index, item) in items.enumerated() {
                let copy = target.appendingPathComponent(item.path)
                switch item.kind {
                case .folder: try makeFolder(copy, mode: 0o700)
                case .file:
                    let hash = try copyFile(origins[item.path]!, copy, item.path, mode: 0o600, expected: item.size, opened)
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
            // A source that does not exist is the same as an empty one. Anything else is an error.
            if errno == ENOENT, path == root { return items.append(Item(path: path, kind: .folder, size: 0, sha256: "", mode: 0o700)) }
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
        guard sources.allSatisfy(UpdatePackage.isSafe), Set(sources.map { $0.lowercased() }).count == sources.count else { return false }
        for item in items {
            let parts = item.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard seen.insert(item.path).inserted, item.size >= 0, (0...0o777).contains(item.mode), sources.contains(parts[0]),
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return false }
            // Parents come first and are folders.
            if parts.count > 1 {
                guard folders.contains(parts.dropLast().joined(separator: "/")) else { return false }
            } else if item.kind != .folder { return false }
            if item.kind == .folder { folders.insert(item.path) }
        }
        return folders.isSuperset(of: sources)
    }

    // `places` says where each source is now.
    fileprivate func check(_ places: [String: URL], restored: Bool) throws {
        var found: [String: Item] = [:], other: [String] = [], origins: [String: URL] = [:], listed: [Item] = []
        for name in sources { try Self.walk(places[name]!, name, root: name, &listed, &other, &origins) }
        guard other.isEmpty else { throw UpdateBackupError.damaged(other[0]) }
        for item in listed { found[item.path] = item }
        for item in items {
            guard let actual = found.removeValue(forKey: item.path), actual.kind == item.kind, actual.size == item.size else {
                throw UpdateBackupError.damaged(item.path)
            }
            if restored, actual.mode != item.mode { throw UpdateBackupError.damaged(item.path) }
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

    // Copies and hashes the same bytes. Without a target it only hashes.
    private static func copyFile(_ from: URL, _ to: URL?, _ name: String, mode: Int, expected: Int, _ opened: (String) throws -> Void = { _ in }) throws -> String {
        let input = open(from.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw UpdateBackupError.unreadable(name) }
        defer { close(input) }
        var before = stat(), after = stat()
        guard fstat(input, &before) == 0, before.st_mode & S_IFMT == S_IFREG else { throw UpdateBackupError.unreadable(name) }
        try opened(name)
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
    enum Phase: String, Codable { case replacing, replaced, undoing, undone, recovering, recovered, finished, abandoning, abandoned }
    // The two sets of data there are during a restore.
    enum Copy: Equatable, Hashable { case original, restored }

    // Where one source is during a restore. Folders are recognized by their
    // number on the volume, which moving does not change, never by name alone.
    // The full path is not used, because the system may move the app's storage.
    private struct Source: Codable {
        let name: String
        // The live place: the folder that holds it, and its name in there.
        let parent: UInt64
        let leaf: String
        let original: UInt64
        let restored: UInt64
        // Whether there was anything in it to lose.
        let originalHadFiles: Bool

        struct State: Equatable { var live, old, new, discarded: UInt64? }

        // Every state there can be, in order: untouched, original moved aside,
        // restored data in place, taken out again, original back.
        var states: [State] {
            [.init(live: original, new: restored), .init(old: original, new: restored), .init(live: restored, old: original),
             .init(old: original, discarded: restored), .init(live: original, discarded: restored)]
        }
    }
    private static let replaced = 2, undone = 4

    private struct Record: Codable {
        var schema = 1
        let backup: BackupReceipt
        // The list of the backup, to check the result without the backup.
        let list: Data
        let volume: String
        let sources: [Source]
        var phase: Phase
        // Which of the states above stays, once the user has decided.
        var kept: Int?
        // Sources that the user knows are empty now.
        var emptied: Set<String> = []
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
              let backup = try? UpdateBackup.decode(saved.list), backup.id == saved.backup.id, backup.owner == saved.backup.owner,
              backup.sources == saved.sources.map(\.name), Set(backup.sources).isSubset(of: live.keys),
              [.recovering, .recovered, .finished].contains(saved.phase) == (saved.kept != nil), saved.kept.map({ [replaced, undone].contains($0) }) ?? true else {
            throw UpdateBackupError.damaged("restore record")
        }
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

    // Everything has to be on one volume, and on the same one as before.
    private func volume() throws -> String {
        var device: dev_t?
        for url in [folder] + live.values.map({ $0.deletingLastPathComponent() }) {
            var info = stat()
            guard lstat(url.path, &info) == 0, device == nil || device == info.st_dev else { throw UpdateBackupError.unreadable("volume") }
            device = info.st_dev
        }
        #if os(Linux)
        return "\(device!)"
        #else
        // The device number can change with a restart, this does not.
        guard let id = try folder.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString else { throw UpdateBackupError.unreadable("volume") }
        return id
        #endif
    }

    private func now(_ source: Source) throws -> Source.State {
        let name = source.name, url = live[name]!
        guard try volume() == record?.volume, try parent(name) == source.parent, Array(url.lastPathComponent.utf8) == Array(source.leaf.utf8) else {
            throw UpdateBackupError.unexpected(name)
        }
        // Never looks through a link in place of one of its own folders.
        for kind in ["old", "new", "discarded"] { _ = try Self.number(place(kind)) }
        return try .init(live: Self.number(url), old: Self.number(place("old", name)), new: Self.number(place("new", name)),
                         discarded: Self.number(place("discarded", name)))
    }

    // Where a source is between two states. Anything else is refused, and
    // nothing is moved or deleted.
    private func state(_ source: Source, _ allowed: ClosedRange<Int>) throws -> Int {
        let now = try now(source)
        guard let index = allowed.first(where: { source.states[$0] == now }) else { throw UpdateBackupError.unexpected(source.name) }
        return index
    }

    private func require(_ index: Int) throws {
        for source in record?.sources ?? [] { _ = try state(source, index...index) }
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
                case 0: try move(current, place("old", name))
                case 1: try move(place("new", name), current)
                case 2: try move(current, place("discarded", name))
                default: try move(place("old", name), current)
                }
            }
        }
        try require(last)
    }

    // The caller keeps every app closed until this returns. `current` is the
    // copy of the app that is installed now.
    func start(_ backupFolder: URL, current: CopyIdentity, available: Int, isClosed: () throws -> Bool) throws {
        guard record == nil else { throw UpdateBackupError.wrongStep }
        try begin(backupFolder, usable(backupFolder, current, available), isClosed)
    }

    private func usable(_ backupFolder: URL, _ current: CopyIdentity, _ available: Int) throws -> (UpdateBackup, BackupReceipt) {
        let (backup, receipt) = try UpdateBackup.verify(backupFolder)
        guard backup.owner.team == current.team, let host = current.hostIdentifier, backup.owner.hostIdentifier == host else { throw UpdateBackupError.differentIdentity }
        // An older app may not understand data written by a newer one.
        guard backup.owner.sequence <= current.sequence else { throw UpdateBackupError.newerData }
        guard Set(backup.sources).isSubset(of: live.keys) else { throw UpdateBackupError.wrongStep }
        guard backup.items.reduce(0, { $0 + $1.size }) <= available - UpdateBackup.spareBytes else { throw UpdateBackupError.notEnoughSpace }
        return (backup, receipt)
    }

    private func begin(_ backupFolder: URL, _ usable: (UpdateBackup, BackupReceipt), _ isClosed: () throws -> Bool) throws {
        let (backup, receipt) = usable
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
        let sources = try backup.sources.map { name -> Source in
            let url = live[name]!, parent = try parent(name)
            // Missing is the same as empty. An app may create it before the user
            // decides, and that must not look like a mistake.
            if try Self.number(url) == nil {
                guard mkdir(url.path, 0o700) == 0 else { throw UpdateBackupError.unreadable(name) }
                try UpdateFile.flushFolder(url.deletingLastPathComponent())
            }
            guard let original = try Self.number(url), let restored = try Self.number(place("new", name)) else { throw UpdateBackupError.unexpected(name) }
            return Source(name: name, parent: parent, leaf: url.lastPathComponent, original: original, restored: restored, originalHadFiles: Self.hasFiles(url) != false)
        }
        try save(Record(backup: receipt, list: list, volume: volume(), sources: sources, phase: .replacing))
        try resume()
    }

    // Finishes whatever was interrupted, and makes sure that the data is where
    // it belongs. Must be called before any app opens. If it throws, none may.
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
        case .replaced: try require(Self.replaced)
        case .undone: try require(Self.undone)
        case .recovering:
            for source in record.sources { try recover(source) }
            try requireKept()
            try change(.recovered)
        case .recovered: try requireKept()
        case .finished: try clear()
        case .abandoning:
            try putWorkAside()
            try change(.abandoned)
            throw UpdateBackupError.needsBackup
        case .abandoned:
            // From a new start that was stopped before it replaced anything.
            try clearUnused()
            throw UpdateBackupError.needsBackup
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
        try require(Self.replaced)
        try change(.undoing)
        try resume()
    }

    // MARK: Recover

    // Which sets of data are still whole, when `resume` refuses because a
    // folder is missing or replaced. Empty when nothing is wrong. Sets are
    // never mixed, because the folders of one set belong together.
    func recoverable() throws -> Set<Copy> {
        guard let record, record.phase != .recovering, try !isInOrder(record) else { return [] }
        let states = try record.sources.map(now)
        return Set([Copy.original, .restored].filter { copy in
            zip(record.sources, states).allSatisfy { source, now in
                let number = copy == .original ? source.original : source.restored
                guard let url = place(of: number, source, now) else { return false }
                return !hadFiles(source, copy) || Self.hasFiles(url) == true
            }
        })
    }

    // Goes on with one of them. Nothing is deleted: folders that are not part
    // of the restore are put aside, and stay until `deleteSetAside`.
    func recover(_ copy: Copy, isClosed: () throws -> Bool) throws {
        guard var next = record, try recoverable().contains(copy) else { throw UpdateBackupError.wrongStep }
        guard try isClosed() else { throw UpdateBackupError.inUse }
        // No app has used it yet, so it must still be exactly what was saved.
        if copy == .restored, next.phase == .replacing {
            let places = try next.sources.map { try ($0.name, place(of: $0.restored, $0, now($0))!) }
            try UpdateBackup.decode(next.list).check(Dictionary(uniqueKeysWithValues: places), restored: true)
        }
        next.phase = .recovering
        next.kept = copy == .restored ? Self.replaced : Self.undone
        try save(next)
        try resume()
    }

    // True when neither set is whole, so that only a backup can help.
    func mustStartOver() throws -> Bool {
        guard let record else { return false }
        if [.abandoning, .abandoned].contains(record.phase) { return true }
        // A file or a link in place of a folder is refused here. Once it is
        // gone, one of the sets may still be whole.
        for source in record.sources {
            for url in [live[source.name]!, place("old"), place("new"), place("discarded"), place("old", source.name), place("new", source.name),
                        place("discarded", source.name)] { _ = try Self.number(url) }
        }
        do {
            guard record.phase == .recovering, let kept = record.kept else { return try !isInOrder(record) && recoverable().isEmpty }
            return try record.sources.contains { source in
                guard let wanted = source.states[kept].live else { return true }
                return try place(of: wanted, source, now(source)) == nil
            }
        } catch UpdateBackupError.unexpected {
            // Other folder numbers, for example on a new phone. Nothing can be told apart.
            return true
        }
    }

    // Gives up on both sets and restores a backup, which can be another one than
    // before. Nothing is deleted: what is left of them is put aside. What the
    // apps have now is the original of the new restore, so it can be undone.
    func startOver(_ backupFolder: URL, current: CopyIdentity, available: Int, isClosed: () throws -> Bool) throws {
        guard try mustStartOver(), var next = record else { throw UpdateBackupError.wrongStep }
        // Looked at first. Without a usable backup nothing changes.
        let usable = try usable(backupFolder, current, available)
        guard try isClosed() else { throw UpdateBackupError.inUse }
        if next.phase != .abandoned {
            next.phase = .abandoning
            next.kept = nil
            try save(next)
            try putWorkAside()
            try change(.abandoned)
        }
        // The record stays until the new one takes its place.
        try begin(backupFolder, usable, isClosed)
    }

    private func putWorkAside() throws {
        if try Self.number(place("aside")) == nil {
            guard mkdir(place("aside").path, 0o700) == 0 else { throw UpdateBackupError.unreadable("aside") }
            try UpdateFile.flushFolder(folder)
        }
        for kind in ["old", "new", "discarded"] where try Self.number(place(kind)) != nil {
            try move(place(kind), place("aside", kind + "." + UUID().uuidString))
        }
    }

    var setAside: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: place("aside").path)) ?? []).sorted() }

    // Only when the user asks for it, and only once nothing is open anymore.
    func deleteSetAside() throws {
        guard record == nil else { throw UpdateBackupError.wrongStep }
        try delete("aside")
    }

    // True when `resume` would go on by itself.
    private func isInOrder(_ record: Record) throws -> Bool {
        do {
            switch record.phase {
            case .replacing: for source in record.sources { _ = try state(source, 0...Self.replaced) }
            case .replaced: try require(Self.replaced)
            case .undoing: for source in record.sources { _ = try state(source, Self.replaced...Self.undone) }
            case .undone: try require(Self.undone)
            case .recovering, .abandoning, .abandoned: break
            case .recovered: try requireKept()
            case .finished:
                try requireKept()
                try requireFiles()
            }
            return true
        } catch let error as UpdateBackupError {
            switch error {
            case .unexpected, .emptied: return false
            default: throw error
            }
        }
    }

    private func place(of number: UInt64, _ source: Source, _ now: Source.State) -> URL? {
        if now.live == number { return live[source.name] }
        return [("old", now.old), ("new", now.new), ("discarded", now.discarded)].first { $0.1 == number }.map { place($0.0, source.name) }
    }

    // Looks again before every move, so it can be stopped and repeated anywhere.
    private func recover(_ source: Source) throws {
        guard let kept = record?.kept, let wanted = source.states[kept].live else { throw UpdateBackupError.wrongStep }
        let name = source.name, current = live[name]!
        let other = kept == Self.replaced ? source.original : source.restored, spare = place(kept == Self.replaced ? "old" : "discarded", name)
        guard try place(of: wanted, source, now(source)) != nil else { throw UpdateBackupError.unexpected(name) }
        for kind in ["old", "discarded", "aside"] where try Self.number(place(kind)) == nil {
            guard mkdir(place(kind).path, 0o700) == 0 else { throw UpdateBackupError.unreadable(kind) }
        }
        try UpdateFile.flushFolder(folder)
        func putAside(_ url: URL) throws { try move(url, place("aside", name + "." + UUID().uuidString)) }

        for url in [current, place("old", name), place("new", name), place("discarded", name)] {
            if let found = try Self.number(url), found != wanted, found != other { try putAside(url) }
        }
        if try Self.number(current) == other {
            if try Self.number(spare) == nil { try move(current, spare) } else { try putAside(current) }
        }
        if let from = try place(of: wanted, source, now(source)), from.path != current.path { try move(from, current) }
        if let from = try place(of: other, source, now(source)), from.path != spare.path { try move(from, spare) }
    }

    // MARK: Finish

    // Only after the user or the app has confirmed the result. The other copy
    // is deleted, but only if everything is exactly where it belongs. A folder
    // that has lost all its files is refused, unless the user knows about it.
    func finish(emptied: Set<String> = []) throws {
        guard var next = record, [.replaced, .undone, .recovered, .finished].contains(next.phase) else { throw UpdateBackupError.wrongStep }
        if next.phase == .replaced { try require(Self.replaced) }
        if next.phase == .undone { try require(Self.undone) }
        next.kept = next.kept ?? (next.phase == .replaced ? Self.replaced : Self.undone)
        next.emptied = emptied
        next.phase = .finished
        try requireKept(next)
        try requireFiles(next)
        try save(next)
        try clear()
    }

    // What stays is where it belongs. The other copy may be gone.
    private func requireKept(_ other: Record? = nil) throws {
        guard let record = other ?? record, let kept = record.kept else { throw UpdateBackupError.wrongStep }
        for source in record.sources {
            let now = try now(source), end = source.states[kept]
            guard now.live == end.live, now.old == nil || now.old == end.old, now.new == nil, now.discarded == nil || now.discarded == end.discarded else {
                throw UpdateBackupError.unexpected(source.name)
            }
        }
    }

    private func requireFiles(_ other: Record? = nil) throws {
        guard let record = other ?? record, let kept = record.kept else { throw UpdateBackupError.wrongStep }
        for source in record.sources where hadFiles(source, kept == Self.replaced ? .restored : .original) && !record.emptied.contains(source.name) {
            guard Self.hasFiles(live[source.name]!) == true else { throw UpdateBackupError.emptied(source.name) }
        }
    }

    private func hadFiles(_ source: Source, _ copy: Copy) -> Bool {
        if copy == .original { return source.originalHadFiles }
        guard let list = record?.list, let backup = try? UpdateBackup.decode(list) else { return true }
        return backup.items.contains { $0.kind == .file && $0.path.hasPrefix(source.name + "/") }
    }

    // nil when it cannot be read, which must never pass for empty or for full.
    private static func hasFiles(_ url: URL) -> Bool? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return nil }
        var unknown = false
        for inner in names.map(url.appendingPathComponent) {
            var info = stat()
            guard lstat(inner.path, &info) == 0 else { unknown = true; continue }
            guard info.st_mode & S_IFMT == S_IFDIR else { return true }
            switch hasFiles(inner) {
            case true?: return true
            case nil: unknown = true
            case false?: break
            }
        }
        return unknown ? nil : false
    }

    // The record goes last, so that copies without a record are never deleted.
    // What stays is looked at once more, because this deletes the only other copy.
    private func clear() throws {
        try requireKept()
        try requireFiles()
        for kind in ["new", "old", "discarded"] { try delete(kind) }
        try UpdateFile.flushFolder(folder)
        guard unlink(place("restore.json").path) == 0 else { throw UpdateBackupError.unreadable("restore record") }
        self.record = nil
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

    // Renamed first, so that a folder under its own name is always whole.
    private func delete(_ kind: String) throws {
        try emptyTrash()
        guard try Self.number(place(kind)) != nil else { return }
        try move(place(kind), place("trash"))
        try emptyTrash()
    }

    // The content of a locked folder can only be deleted once it is open. Every
    // folder is opened before it is looked into.
    private static func unlock(_ folder: URL) {
        chmod(folder.path, 0o700)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            let inner = folder.appendingPathComponent(name)
            var info = stat()
            if lstat(inner.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { unlock(inner) }
        }
    }

    private func emptyTrash() throws {
        let trash = place("trash")
        guard try Self.number(trash) != nil else { return }
        Self.unlock(trash)
        do { try FileManager.default.removeItem(at: trash) } catch { throw UpdateBackupError.unreadable("trash") }
    }
}
