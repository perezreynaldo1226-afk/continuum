// From qualification/phase4/UpdateBackupTests.swift at 418dacb9c9dec6667afd6308ca5df4262f7fd30e. Adapted: the one check of the update
// journal's staging (in restores) stays with the journal in qualification/phase4; the backup checks are unchanged.
import CryptoKit
import Foundation
@testable import DataEngine
#if canImport(Darwin)
import Darwin
#endif

extension UpdateContractTests {
    static let plenty = 1 << 40

    static func write(_ text: String, _ url: URL, mode: mode_t = 0o644) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try require(chmod(url.path, mode) == 0, "mode")
    }
    // Two sources with data, and one that does not exist yet.
    static func sources(_ root: URL) -> [UpdateBackup.Source] {
        ["Data", "Groups", "Tweaks"].map { .init(name: $0, url: root.appendingPathComponent("live/" + $0)) }
    }
    static func live(_ root: URL) -> [String: URL] { Dictionary(uniqueKeysWithValues: sources(root).map { ($0.name, $0.url) }) }

    static func fill(_ root: URL, _ text: String) throws {
        let data = root.appendingPathComponent("live/Data")
        try write(text, data.appendingPathComponent("A/Documents/save.db"), mode: 0o600)
        try write(String(repeating: text, count: 90_000), data.appendingPathComponent("A/big"))
        try write("", data.appendingPathComponent("A/empty"))
        try write(text, data.appendingPathComponent("B/\u{E9} name.txt"))
        try write(text, root.appendingPathComponent("live/Groups/g/file"))
        try FileManager.default.createDirectory(at: data.appendingPathComponent("A/no files"), withIntermediateDirectories: true)
    }
    static func ready() throws -> URL {
        let root = try folder()
        try fill(root, "old")
        return root
    }
    static func back(_ root: URL, _ name: String = "backup", available: Int = plenty, isClosed: () throws -> Bool = { true }) throws -> UpdateBackup {
        try UpdateBackup.create(sources(root), in: root.appendingPathComponent(name), owner: identity(11), now: now, available: available, isClosed: isClosed)
    }
    // Everything below `live`: names, modes and content.
    static func picture(_ root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        let top = root.appendingPathComponent("live")
        for case let path as String in FileManager.default.enumerator(atPath: top.path)! {
            let url = top.appendingPathComponent(path)
            var info = stat()
            try require(lstat(url.path, &info) == 0, path)
            let kind = info.st_mode & S_IFMT, mode = String(info.st_mode & 0o777, radix: 8)
            if kind == S_IFLNK { result[path] = "-> " + (try FileManager.default.destinationOfSymbolicLink(atPath: url.path)) }
            else if kind == S_IFREG { result[path] = mode + " " + updateHex(SHA256.hash(data: try Data(contentsOf: url))) }
            else { result[path] = mode }
        }
        return result
    }

    static func backups() throws {
        let root = try ready(), data = root.appendingPathComponent("live/Data")
        try FileManager.default.createSymbolicLink(atPath: data.appendingPathComponent("A/inside").path, withDestinationPath: "../B/x")
        try FileManager.default.createSymbolicLink(atPath: data.appendingPathComponent("A/outside").path, withDestinationPath: "../../Groups")
        try FileManager.default.createSymbolicLink(atPath: data.appendingPathComponent("A/absolute").path, withDestinationPath: "/etc")
        try require(mkfifo(data.appendingPathComponent("A/pipe").path, 0o600) == 0, "pipe created")
        let secrets = ["ALTCertificate.p12", "PairingFile_RemoteRP.plist", "PairingFile_Lockdown.plist", "ALTPairingFile.mobiledevicepairing", "embedded.mobileprovision"]
        for name in secrets { try write("secret", data.appendingPathComponent("A/" + name)) }
        let made = try back(root)
        try require(Set(made.skipped) == Set((secrets + ["inside", "outside", "absolute", "pipe"]).map { "Data/A/" + $0 }), "left out and listed")
        let checked = try UpdateBackup.verify(root.appendingPathComponent("backup"))
        try require(checked.backup == made && checked.receipt.id == made.id && checked.receipt.owner == identity(11), "read back")
        try require(!made.items.contains { $0.path.hasPrefix("Data/A/inside") } && made.sources == ["Data", "Groups", "Tweaks"], "content")

        func refuses(_ error: UpdateBackupError, _ name: String, _ body: () throws -> Void) throws { try rejects(error, name, body) }
        func gone(_ name: String) throws { try require(!FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path), "nothing left behind") }
        try refuses(.inUse, "open app") { _ = try back(root, "b1", isClosed: { false }) }
        var asked = 0
        try refuses(.inUse, "app opened meanwhile") { _ = try back(root, "b1", isClosed: { asked += 1; return asked == 1 }) }
        try gone("b1")
        let size = made.items.reduce(0) { $0 + $1.size }
        try refuses(.notEnoughSpace, "one byte short") { _ = try back(root, "b1", available: size + UpdateBackup.spareBytes - 1) }
        _ = try back(root, "exact", available: size + UpdateBackup.spareBytes)
        try refuses(.unreadable("backup folder"), "folder in use") { _ = try back(root, "exact") }
        try require(try UpdateBackup.verify(root.appendingPathComponent("exact")).backup.items == made.items, "existing backup untouched")
        let twice = [UpdateBackup.Source(name: "a", url: data), .init(name: "A", url: data)]
        for wrong in [twice, [.init(name: "../a", url: data)]] {
            try refuses(.unreadable("sources"), "unusable names") {
                _ = try UpdateBackup.create(wrong, in: root.appendingPathComponent("b1"), owner: identity(11), now: now, available: plenty) { true }
            }
        }
        try refuses(.unreadable("link"), "source is a link") {
            _ = try UpdateBackup.create([.init(name: "link", url: data.appendingPathComponent("A/inside"))], in: root.appendingPathComponent("b1"),
                                        owner: identity(11), now: now, available: plenty) { true }
        }
        // Damage of every kind is found.
        func edited(_ from: String, _ to: String) -> (URL) throws -> Void {
            { folder in
                let url = folder.appendingPathComponent("backup.json"), text = try String(contentsOf: url, encoding: .utf8)
                try require(text.contains(from), from)
                try Data(text.replacingOccurrences(of: from, with: to).utf8).write(to: url)
            }
        }
        func damaged(_ what: String, _ change: (URL) throws -> Void) throws {
            let copy = root.appendingPathComponent("copy")
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: root.appendingPathComponent("backup"), to: copy)
            try change(copy)
            try refuses(.damaged(what), what) { _ = try UpdateBackup.verify(copy) }
        }
        let save = "Data/A/Documents/save.db"
        try damaged(save) { try Data("OLD".utf8).write(to: $0.appendingPathComponent("data/" + save)) }
        try damaged(save) { try FileManager.default.removeItem(at: $0.appendingPathComponent("data/" + save)) }
        try damaged(save) {
            try FileManager.default.removeItem(at: $0.appendingPathComponent("data/" + save))
            try FileManager.default.createSymbolicLink(atPath: $0.appendingPathComponent("data/" + save).path, withDestinationPath: "x")
        }
        try damaged("Data/extra") { try Data().write(to: $0.appendingPathComponent("data/Data/extra")) }
        try damaged("Extra") { try FileManager.default.createDirectory(at: $0.appendingPathComponent("data/Extra"), withIntermediateDirectories: false) }
        try damaged("Data/A/inside") {
            try FileManager.default.createSymbolicLink(atPath: $0.appendingPathComponent("data/Data/A/inside").path, withDestinationPath: "../B/y")
        }
        // A backup never holds a link, whatever its list says.
        try damaged("list", edited("\"kind\":\"file\"", "\"kind\":\"link\""))
        try damaged("list", edited("[\"Data\",\"Groups\",\"Tweaks\"]", "[\"Data\",\"Groups\",\"Tweaks\",\"More\"]"))
        let empty = root.appendingPathComponent("empty")
        _ = try UpdateBackup.create([.init(name: "Data", url: root.appendingPathComponent("none"))], in: empty, owner: identity(11), now: now, available: plenty) { true }
        try require(UpdateBackup.verify(empty).backup.items.map(\.path) == ["Data"], "nothing to save")
        for (name, change) in [("missing", { _ in }), ("a file", { try Data().write(to: $0) }), ("a link", { try FileManager.default.createSymbolicLink(at: $0, withDestinationURL: data) }),
                               ("unreadable", { mkdir($0.path, 0) })] as [(String, (URL) throws -> Void)] {
            let content = empty.appendingPathComponent("data")
            if name == "missing" { try FileManager.default.removeItem(at: content.appendingPathComponent("Data")) }
            try require(rmdir(content.path) == 0 || unlink(content.path) == 0 || !FileManager.default.fileExists(atPath: content.path), "removed")
            try change(content)
            // An administrator can read it anyway.
            if name == "unreadable", geteuid() == 0 { continue }
            try refuses(.damaged("backup folder"), "content is " + name) { _ = try UpdateBackup.verify(empty) }
        }
        try damaged("list") { try FileManager.default.removeItem(at: $0.appendingPathComponent("backup.json")) }
        try damaged("list", edited("Data\\/A\\/Documents\\/save.db", "Data\\/..\\/..\\/save.db"))
        try damaged("list", edited("Data\\/A\\/Documents\\/save.db", "Data\\/A\\/inside\\/save.db"))
        try damaged("list", edited("Data\\/A\\/Documents\\/save.db", "Other\\/save.db"))
        try damaged("list", edited("Data\\/A\\/Documents\\/save.db", "Data\\/A\\/big"))
        try damaged("list", edited("[\"Data\",\"Groups\"", "[\"Data\",\"Other\""))
        let newer = root.appendingPathComponent("newer")
        try FileManager.default.copyItem(at: root.appendingPathComponent("backup"), to: newer)
        try edited("\"schema\":1", "\"schema\":2")(newer)
        try refuses(.unsupportedSchema, "newer backup") { _ = try UpdateBackup.verify(newer) }

        // A file written while it is copied is not saved as if it were complete.
        let busy = data.appendingPathComponent("B/log")
        for (name, size, change) in [
            ("longer", 1, { file in file.seekToEndOfFile(); file.write(Data("y".utf8)) }),
            ("shorter", 1, { file in file.truncateFile(atOffset: 0) }),
            ("as long as before", 4_000_000, { file in file.write(Data("y".utf8)) })
        ] as [(String, Int, (FileHandle) -> Void)] {
            try write(String(repeating: "x", count: size), busy)
            var changed = false
            // File times are only so exact.
            Thread.sleep(forTimeInterval: 0.05)
            try refuses(.changedWhileCopying("Data/B/log"), "written while copied, " + name) {
                _ = try UpdateBackup.create(sources(root), in: root.appendingPathComponent("b1"), owner: identity(11), now: now, available: plenty, opened: { path in
                    guard path == "Data/B/log", let file = FileHandle(forWritingAtPath: busy.path) else { return }
                    change(file)
                    file.closeFile()
                    changed = true
                }) { true }
            }
            try require(changed, "written")
            try gone("b1")
        }

        // A read-only source must stay movable.
        let sealed = root.appendingPathComponent("sealed")
        try FileManager.default.createDirectory(at: sealed, withIntermediateDirectories: false)
        try require(chmod(sealed.path, 0o500) == 0, "mode")
        let kept = try UpdateBackup.create([.init(name: "sealed", url: sealed)], in: root.appendingPathComponent("b2"), owner: identity(11), now: now, available: plenty) { true }
        try require(kept.items.first?.mode == 0o700, "source folder stays writable")
        print("PASS: backup")
    }

    static func begin(_ restore: UpdateRestore, _ root: URL, current: CopyIdentity = identity(12), available: Int = plenty, isClosed: () throws -> Bool = { true }) throws {
        try restore.start(root.appendingPathComponent("backup"), current: current, available: available, isClosed: isClosed)
    }

    // Data as backed up, then changed: other content, a new file, one source
    // that did not exist, one that is gone, and read-only folders in both.
    static func changed() throws -> (root: URL, saved: [String: String], current: [String: String]) {
        let root = try ready(), locked = root.appendingPathComponent("live/Data/A/locked")
        try write("old", locked.appendingPathComponent("file"), mode: 0o400)
        try require(chmod(locked.path, 0o500) == 0, "mode")
        _ = try back(root)
        var saved = try picture(root)
        // Missing in the backup comes back as an empty folder.
        saved["Tweaks"] = "700"
        try fill(root, "new")
        try FileManager.default.removeItem(at: root.appendingPathComponent("live/Groups"))
        try write("new", root.appendingPathComponent("live/Tweaks/added.dylib"))
        try write("new", root.appendingPathComponent("live/Data/C/added"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("restore"), withIntermediateDirectories: false)
        return (root, saved, try picture(root))
    }

    // Nothing was changed since the backup, so each copy has all of the other.
    static func same() throws -> URL {
        let root = try ready(), base = root.appendingPathComponent("live"), locked = base.appendingPathComponent("Data/A/locked")
        try write("old", locked.appendingPathComponent("file"), mode: 0o400)
        for path in try FileManager.default.subpathsOfDirectory(atPath: base.path) {
            let url = base.appendingPathComponent(path)
            var info = stat()
            if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK || UpdateBackup.isSecret(url.lastPathComponent) { try FileManager.default.removeItem(at: url) }
        }
        try require(chmod(locked.path, 0o500) == 0, "mode")
        _ = try back(root)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("restore"), withIntermediateDirectories: false)
        return root
    }

    // As before the restore. A folder that was missing is an empty one now.
    static func undone(_ current: [String: String]) -> [String: String] { current.merging(["Groups": "700"], uniquingKeysWith: { old, _ in old }) }

    static func restoreChild(_ root: URL, action: String, killAt: Int) throws {
        var count = 0
        let restore = try UpdateRestore(folder: root.appendingPathComponent("restore"), live: live(root)) { _ in
            if count == killAt { kill(getpid(), SIGKILL) }
            count += 1
        }
        switch action {
        case "start": try begin(restore, root)
        case "undo": try restore.undo { true }
        case "resume": try restore.resume()
        case "recover original": try restore.recover(.original) { true }
        case "recover restored": try restore.recover(.restored) { true }
        case "delete aside": try restore.deleteSetAside(backup: root.appendingPathComponent("whole"), current: identity(12))
        case "start over": try restore.startOver(root.appendingPathComponent("backup"), current: identity(12), available: plenty) { true }
        default: try restore.finish()
        }
    }
    // true: the process reached the step and was killed there.
    static func run(_ root: URL, _ action: String, killAt: Int) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["restore-child", root.path, action, "\(killAt)"]
        try process.run()
        process.waitUntilExit()
        let killed = process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL
        try require(killed || (process.terminationReason == .exit && process.terminationStatus == 0), "\(action) \(killAt)")
        return killed
    }

    // A backup with everything that one copy aside has, as far as a backup can.
    static func twin(_ root: URL, _ entry: String) throws -> URL {
        let copy = root.appendingPathComponent("restore/aside/" + entry), first = String(entry.split(separator: ".")[0]), names = ["Data", "Groups", "Tweaks"]
        let sources: [UpdateBackup.Source] = names.contains(first) ? [.init(name: first, url: copy)]
            : try FileManager.default.contentsOfDirectory(atPath: copy.path).map { .init(name: $0, url: copy.appendingPathComponent($0)) }
        let url = root.appendingPathComponent("twin." + entry)
        _ = try UpdateBackup.create(sources, in: url, owner: identity(12), now: now, available: plenty) { true }
        return url
    }
    // The backup of the restore never costs a file that it does not have. After
    // that, every copy goes with a backup of its own.
    static func deleteAll(_ restore: UpdateRestore, _ root: URL, _ name: String) throws {
        let manager = FileManager.default
        func contents() throws -> Set<String> {
            var found: Set<String> = []
            for place in ["live", "restore", "backup/data"] {
                let base = root.appendingPathComponent(place)
                for path in try manager.subpathsOfDirectory(atPath: base.path) where !path.hasSuffix(".json") {
                    let url = base.appendingPathComponent(path)
                    var info = stat()
                    guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
                    found.insert(path.components(separatedBy: "/").last! + updateHex(SHA256.hash(data: try Data(contentsOf: url))))
                }
            }
            return found
        }
        let before = try contents()
        do { try restore.deleteSetAside(backup: root.appendingPathComponent("backup"), current: identity(12)) } catch UpdateBackupError.changed("backup") {}
        try require(contents() == before, name + ": every file is still somewhere")
        for entry in restore.setAside {
            let copy = root.appendingPathComponent("restore/aside/" + entry)
            let special = try manager.subpathsOfDirectory(atPath: copy.path).contains {
                var info = stat()
                let url = copy.appendingPathComponent($0)
                return UpdateBackup.isSecret(url.lastPathComponent) || (lstat(url.path, &info) == 0 && ![S_IFREG, S_IFDIR].contains(info.st_mode & S_IFMT))
            }
            let backup = try twin(root, entry)
            if special {
                try rejects(UpdateBackupError.changed("backup"), name + ": links and secrets") { try restore.deleteSetAside(backup: backup, current: identity(12)) }
                continue
            }
            try restore.deleteSetAside(backup: backup, current: identity(12))
            try require(!restore.setAside.contains(entry), name + ": deleted with its own backup")
        }
    }

    // Something is lost in the middle of a restore. The set that is still whole
    // can be chosen, and nothing is deleted by choosing it.
    static func recoveries() throws {
        typealias Change = (URL) throws -> Void
        let manager = FileManager.default
        func open(_ root: URL) throws -> UpdateRestore { try UpdateRestore(folder: root.appendingPathComponent("restore"), live: live(root)) }
        func left(_ root: URL) throws -> [String] { try manager.contentsOfDirectory(atPath: root.appendingPathComponent("restore").path).filter { !["restore.lock", "kept.json"].contains($0) } }
        func lose(_ path: String) -> Change { { try manager.moveItem(at: $0.appendingPathComponent(path), to: $0.appendingPathComponent("away")) } }
        func swap(_ path: String) -> Change {
            { root in
                try lose(path)(root)
                try write("stranger", root.appendingPathComponent(path + "/file"))
            }
        }
        func prepare(_ steps: [(String, Int)], _ change: Change) throws -> (URL, [String: String], [String: String]) {
            let (root, saved, current) = try changed()
            for (action, killAt) in steps { try require(run(root, action, killAt: killAt) == (killAt >= 0), "\(action) \(killAt)") }
            try change(root)
            return (root, saved, undone(current))
        }
        let start = [("start", -1)], undo = start + [("undo", -1)]
        for (name, steps, change, copy, strangers) in [
            ("new copy lost", [("start", 1)], lose("restore/new/Data"), .original, 0),
            ("new copy lost, one moved", [("start", 2)], lose("restore/new/Data"), .original, 0),
            ("new copy replaced", [("start", 1)], swap("restore/new/Data"), .original, 1),
            ("original lost", [("start", 2)], lose("restore/old/Data"), .restored, 0),
            ("data in the gap", [("start", 2)], { try write("stranger", $0.appendingPathComponent("live/Data/file")) }, .original, 1),
            ("data in the gap, going on", [("start", 2)], { try write("stranger", $0.appendingPathComponent("live/Data/file")) }, .restored, 1),
            ("restored data lost", start, lose("live/Data"), .original, 0),
            ("restored data replaced", start, swap("live/Data"), .original, 1),
            ("original lost before the decision", start, lose("restore/old/Data"), .restored, 0),
            ("undo without the original", start + [("undo", 1)], lose("restore/old/Data"), .restored, 0),
            ("undo without the restored data", start + [("undo", 1)], lose("restore/discarded/Data"), .original, 0),
            ("original lost after the undo", undo, lose("live/Data"), .restored, 0),
            ("kept data lost while finishing", start + [("finish", 0)], swap("live/Data"), .original, 1),
            ("kept original lost while finishing", undo + [("finish", 0)], lose("live/Data"), .restored, 0),
            ("kept data emptied while finishing", start + [("finish", 0)], { root in
                chmod(root.appendingPathComponent("live/Data/A/locked").path, 0o700)
                for name in try manager.contentsOfDirectory(atPath: root.appendingPathComponent("live/Data").path) { try manager.removeItem(at: root.appendingPathComponent("live/Data/" + name)) }
            }, .original, 0)
        ] as [(String, [(String, Int)], Change, UpdateRestore.Copy, Int)] {
            // Stopped at every point of the recovery, and once more while going on.
            var killAt = -1, stopped = true
            while stopped {
                let (root, saved, current) = try prepare(steps, change)
                do {
                    let restore = try open(root)
                    do {
                        try restore.resume()
                        throw Failure.assertion(name + ": accepted")
                    } catch is UpdateBackupError {}
                    try require(restore.recoverable().contains(copy), name + ": can be recovered")
                    let other: UpdateRestore.Copy = copy == .original ? .restored : .original
                    if !name.contains("gap") { try rejects(name.contains("emptied") ? UpdateBackupError.changed(other.rawValue) : .wrongStep, name + ": the lost set") { try restore.recover(other) { true } } }
                    try rejects(UpdateBackupError.inUse, name + ": open app") { try restore.recover(copy) { false } }
                }
                stopped = try run(root, copy == .original ? "recover original" : "recover restored", killAt: killAt)
                if killAt < 0 { stopped = true } else if stopped { _ = try run(root, "resume", killAt: killAt % 3) }
                killAt += 1
                let restore = try open(root)
                try restore.resume()
                try require(restore.phase == .recovered && restore.recoverable().isEmpty, name + ": recovered")
                try require(try picture(root) == (copy == .original ? current : saved), "\(name), stopped at \(killAt): data")
                try require(restore.setAside.count == strangers, name + ": strangers kept")
                try rejects(UpdateBackupError.wrongStep, "deleting too early") { try restore.deleteSetAside(backup: root.appendingPathComponent("backup"), current: identity(12)) }
                try restore.finish()
                let aside = restore.setAside
                try require(try picture(root) == (copy == .original ? current : saved) && left(root) == (aside.isEmpty ? [] : ["aside"]), name + ": finished")
                let found = aside.filter { (try? String(contentsOf: root.appendingPathComponent("restore/aside/\($0)/file"), encoding: .utf8)) == "stranger" }
                // The other set is there as well, unless it was lost or this one has all of it.
                try require(found.count == strangers && aside.count <= strangers + 1, "stranger is whole")
                try restore.resume()
                try require(restore.setAside == aside, "kept until asked")
                try deleteAll(restore, root, name)
            }
            try require(killAt > 1, name + ": was stopped")
        }

        do {
            // Nothing is wrong, or nothing is whole.
            let (root, _, _) = try prepare(start) { _ in }
            do {
                let restore = try open(root)
                try require(restore.recoverable().isEmpty, "nothing to recover")
                try rejects(UpdateBackupError.wrongStep, "recovering for no reason") { try restore.recover(.original) { true } }
            }
            try manager.moveItem(at: root.appendingPathComponent("live/Data"), to: root.appendingPathComponent("away"))
            try manager.moveItem(at: root.appendingPathComponent("restore/old/Groups"), to: root.appendingPathComponent("away2"))
            let restore = try open(root)
            try require(restore.recoverable().isEmpty, "parts of two sets are not one")
            for copy in [UpdateRestore.Copy.original, .restored] { try rejects(UpdateBackupError.wrongStep, "mixed") { try restore.recover(copy) { true } } }
            try require(manager.fileExists(atPath: root.appendingPathComponent("live/Groups/g/file").path) && restore.phase == .replaced, "nothing touched")
        }
        do {
            // The unpacked copy was changed before any app could use it.
            let (root, _, current) = try prepare([("start", 2)]) {
                try write("stranger", $0.appendingPathComponent("live/Data/file"))
                try write("bad", $0.appendingPathComponent("restore/new/Data/A/empty"))
            }
            let restore = try open(root)
            try rejects(UpdateBackupError.changed("restored"), "damaged copy") { try restore.recover(.restored, acceptingChanges: true) { true } }
            try require(restore.phase == .replacing && restore.setAside.isEmpty, "nothing changed")
            try restore.recover(.original) { true }
            try require(try picture(root) == current, "original instead")
        }
        for keepsRestored in [true, false] {
            // Half deleted data must never be offered again.
            let steps = (keepsRestored ? start : undo) + [("finish", 0)]
            var killAt = 0
            while true {
                let (root, saved, current) = try prepare(steps) { _ in }
                guard try run(root, "resume", killAt: killAt) else { break }
                killAt += 1
                let other = root.appendingPathComponent(keepsRestored ? "restore/old" : "restore/discarded")
                let deleting = !["Data", "Groups", "Tweaks"].allSatisfy { manager.fileExists(atPath: other.appendingPathComponent($0).path) }
                if manager.fileExists(atPath: root.appendingPathComponent("restore/restore.json").path) {
                    try lose("live/Data")(root)
                    let restore = try open(root)
                    try rejects(UpdateBackupError.unexpected("Data"), "kept data lost") { try restore.resume() }
                    try require(restore.recoverable() == (deleting ? [] : [keepsRestored ? .original : .restored]), "only whole data, \(killAt)")
                    try manager.moveItem(at: root.appendingPathComponent("away"), to: root.appendingPathComponent("live/Data"))
                }
                try open(root).resume()
                try require(try picture(root) == (keepsRestored ? saved : current) && left(root) == ["aside"], "finishing goes on")
            }
            try require(killAt > 2, "stopped while finishing")
        }
        // An administrator can read everything.
        if geteuid() != 0 {
            // What cannot be read is no evidence, and what could not be read before may be lost.
            let (root, _, _) = try prepare(start) { _ in }, folder = root.appendingPathComponent("live/Groups/g")
            let restore = try open(root)
            // Its own permissions go back afterwards (they depend on the umask it was made under; they're checked).
            let mode = try manager.attributesOfItem(atPath: folder.path)[.posixPermissions] as! NSNumber
            chmod(folder.path, 0)
            try require(restore.condition(.restored) == .changed && restore.recoverable() == [.original], "unreadable data")
            chmod(folder.path, mode_t(mode.uint16Value))
            try require(restore.finish() == .verified, "readable again")
            let closed = root.appendingPathComponent("live/Groups/closed")
            try manager.createDirectory(at: closed, withIntermediateDirectories: false)
            chmod(closed.path, 0)
            try begin(restore, root)
            try restore.undo { true }
            // Locked folders in the copy that goes do not stop it from being put aside.
            try require(restore.finish() == .incomplete && restore.setAside.count == 2 && restore.isIncomplete, "an original that was never read is not whole")
            chmod(closed.path, 0o700)
        }
        do {
            // A backup that never had more than folders is not an emptied one.
            let root = try ready()
            for name in try manager.contentsOfDirectory(atPath: root.appendingPathComponent("live/Groups").path) { try manager.removeItem(at: root.appendingPathComponent("live/Groups/" + name)) }
            try manager.createDirectory(at: root.appendingPathComponent("live/Groups/empty"), withIntermediateDirectories: false)
            _ = try back(root)
            try manager.createDirectory(at: root.appendingPathComponent("restore"), withIntermediateDirectories: false)
            let restore = try open(root)
            try begin(restore, root)
            try restore.finish()
            try require(left(root).isEmpty, "only folders")
        }
        for (steps, other, copy) in [(start, "restore/old/Data", .restored), (undo, "restore/discarded/Data", .original)] as [([(String, Int)], String, UpdateRestore.Copy)] {
            // The other copy is missing. That has to be settled first, not skipped.
            let (root, _, _) = try prepare(steps, lose(other)), restore = try open(root), phase = restore.phase
            try rejects(UpdateBackupError.unexpected("Data"), "finishing without the other copy") { try restore.finish() }
            try require(restore.phase == phase, "not decided")
            // Lost after the recovery as well.
            try restore.recover(copy) { true }
            try manager.moveItem(at: root.appendingPathComponent("live/Data"), to: root.appendingPathComponent("away2"))
            try rejects(UpdateBackupError.unexpected("Data"), "opening without the kept copy") { try restore.resume() }
            try rejects(UpdateBackupError.unexpected("Data"), "finishing without the kept copy") { try restore.finish() }
            try require(restore.phase == .recovered && manager.fileExists(atPath: root.appendingPathComponent("away2").path), "still not decided")
        }
        do {
            // One of the restore folders was replaced by a link.
            let (root, _, _) = try prepare(start) { root in
                try manager.moveItem(at: root.appendingPathComponent("restore/old"), to: root.appendingPathComponent("away"))
                try manager.createSymbolicLink(at: root.appendingPathComponent("restore/old"), withDestinationURL: root.appendingPathComponent("away"))
            }
            let restore = try open(root)
            try rejects(UpdateBackupError.unexpected("old"), "link") { try restore.resume() }
            try rejects(UpdateBackupError.unexpected("old"), "link") { try restore.finish() }
        }
        print("PASS: recovery from lost copies")
    }

    // Neither set is whole. A backup goes in place, and nothing that is left is deleted.
    static func restarts() throws {
        let manager = FileManager.default
        func open(_ root: URL) throws -> UpdateRestore { try UpdateRestore(folder: root.appendingPathComponent("restore"), live: live(root)) }
        func left(_ root: URL) throws -> [String] { try manager.contentsOfDirectory(atPath: root.appendingPathComponent("restore").path).filter { !["restore.lock", "kept.json"].contains($0) } }
        func lose(_ root: URL, _ paths: [String]) throws {
            for path in paths {
                if path.hasPrefix("!") {
                    // The folders stay what they are, only the content is damaged.
                    let url = root.appendingPathComponent(String(path.dropFirst()))
                    try (path.hasSuffix("Groups") ? Data("damage".utf8).write(to: url.appendingPathComponent("damage")) : Data("damage".utf8).write(to: url))
                    continue
                }
                try manager.moveItem(at: root.appendingPathComponent(path), to: root.appendingPathComponent("away" + UUID().uuidString)) }
        }
        // Every file there is, by its number and content.
        func files(_ root: URL) throws -> Set<String> {
            var found: Set<String> = []
            for place in ["live", "restore"] {
                let base = root.appendingPathComponent(place)
                for path in try manager.subpathsOfDirectory(atPath: base.path) where !path.hasPrefix("restore.") {
                    let url = base.appendingPathComponent(path)
                    var info = stat()
                    guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
                    found.insert("\(info.st_ino) \(try Data(contentsOf: url).base64EncodedString())")
                }
            }
            return found
        }
        let backup = { (root: URL) in root.appendingPathComponent("backup") }
        let start = [("start", -1)], undo = start + [("undo", -1)]
        for (name, steps, lost) in [
            ("before anything was moved", [("start", 1)], ["live/Data", "restore/new/Groups"]),
            ("while replacing", [("start", 2)], ["restore/old/Data", "restore/new/Data"]),
            ("before the decision", start, ["live/Data", "restore/old/Groups"]),
            ("while undoing", start + [("undo", 1)], ["restore/old/Data", "restore/discarded/Data"]),
            ("after the undo", undo, ["live/Groups", "restore/discarded/Data"]),
            ("while finishing", start + [("finish", 0)], ["live/Data", "restore/old/Data"]),
            ("while recovering", start, ["restore/old/Data"]),
            ("after recovering", start, ["restore/old/Data"]),
            ("new folder numbers", start, []),
            ("damaged while replacing", [("start", 2)], ["!restore/old/Data/A/big", "!restore/new/Data/A/big"]),
            ("damaged after replacing", [("start", 7)], ["!live/Data/A/big", "!restore/old/Groups"]),
            ("damaged while undoing", start + [("undo", 1)], ["!restore/old/Data/A/big", "!live/Groups/g/file"]),
            ("damaged after undoing", start + [("undo", 6)], ["!live/Data/A/big", "!restore/discarded/Data/A/big"]),
            ("damaged while recovering", start, ["restore/old/Data"]),
            ("damaged while finishing", start + [("finish", 0)], ["!live/Data/A/big", "!restore/old/Data/A/big"])
        ] as [(String, [(String, Int)], [String])] {
            func broken() throws -> (URL, [String: String]) {
                var (root, saved, _) = try changed()
                for (action, killAt) in steps { try require(run(root, action, killAt: killAt) == (killAt >= 0), "\(name): \(action)") }
                try lose(root, lost)
                if name.contains("recovering") {
                    let stops = !name.hasPrefix("after")
                    try require(run(root, "recover restored", killAt: stops ? 0 : -1) == stops, name)
                    try lose(root, [name.hasPrefix("damaged") ? "!live/Data/A/big" : "live/Data"])
                }
                if name == "new folder numbers" {
                    let copy = try folder().appendingPathComponent("copy")
                    try manager.copyItem(at: root, to: copy)
                    root = copy
                }
                return (root, saved)
            }
            var killAt = 0, stopped = true, sawEmpty = false
            while stopped {
                let (root, saved) = try broken(), before = try files(root)
                do {
                    let restore = try open(root)
                    try rejects(UpdateBackupError.wrongStep, name + ": plain start") { try begin(restore, root) }
                    do {
                        try restore.resume()
                        throw Failure.assertion(name + ": accepted")
                    } catch is UpdateBackupError {}
                    // It may have gone on to the point where the damage shows.
                    let phase = restore.phase, tree = try picture(root)
                    try require(restore.mustStartOver(), name + ": only a backup helps")
                    // Nothing changes without a backup that can be used, or with an open app.
                    try rejects(UpdateBackupError.inUse, name + ": open app") { try restore.startOver(backup(root), current: identity(12), available: plenty) { false } }
                    try rejects(UpdateBackupError.notEnoughSpace, name + ": full") { try restore.startOver(backup(root), current: identity(12), available: 0) { true } }
                    try rejects(UpdateBackupError.newerData, name + ": older app") { try restore.startOver(backup(root), current: identity(10), available: plenty) { true } }
                    do {
                        try restore.startOver(root.appendingPathComponent("nothing"), current: identity(12), available: plenty) { true }
                        throw Failure.assertion(name + ": no backup")
                    } catch is UpdateBackupError {}
                    try require(restore.phase == phase && picture(root) == tree && files(root) == before && restore.setAside.isEmpty, name + ": untouched")
                }
                stopped = try run(root, "start over", killAt: killAt)
                let restore = try open(root)
                if stopped {
                    // It stays closed until a backup is in place, at every start.
                    for _ in 0..<2 {
                        do {
                            try restore.resume()
                            try require(restore.phase == .replaced, "\(name): opened after step \(killAt)")
                        } catch UpdateBackupError.needsBackup {
                            try require(restore.phase == .abandoned && restore.mustStartOver() && restore.recoverable().isEmpty, name + ": waits")
                            try rejects(UpdateBackupError.wrongStep, "deleting too early") { try restore.deleteSetAside(backup: root.appendingPathComponent("backup"), current: identity(12)) }
                            try rejects(UpdateBackupError.wrongStep, "nothing to finish") { try restore.finish() }
                            try require(!manager.fileExists(atPath: root.appendingPathComponent("restore/new").path), "a half unpacked copy takes no space")
                            sawEmpty = true
                        }
                    }
                    try require(files(root).isSuperset(of: before), "\(name): kept after step \(killAt)")
                    if restore.phase == .abandoned { try restore.startOver(backup(root), current: identity(12), available: plenty) { true } }
                }
                try restore.resume()
                try require(restore.phase == .replaced && picture(root) == saved, "\(name): restored after step \(killAt)")
                try require(files(root).isSuperset(of: before), name + ": nothing deleted")
                try require(!restore.mustStartOver(), name + ": in order")
                try rejects(UpdateBackupError.wrongStep, name + ": again") { try restore.startOver(backup(root), current: identity(12), available: plenty) { true } }
                try restore.finish()
                try require(picture(root) == saved && left(root) == ["aside"], name + ": finished")
                try deleteAll(restore, root, name)
                killAt += 1
            }
            try require(killAt > 8 && sawEmpty, name + ": was stopped")
        }
        do {
            // One set is whole, or would be without the file in its way.
            let (root, _, _) = try changed()
            try require(!run(root, "start", killAt: -1), "prepared")
            let restore = try open(root)
            try require(!restore.mustStartOver(), "nothing is wrong")
            try lose(root, ["live/Data"])
            try require(!restore.mustStartOver(), "the original is whole")
            try rejects(UpdateBackupError.wrongStep, "giving up a whole set") { try restore.startOver(backup(root), current: identity(12), available: plenty) { true } }
            try write("file", root.appendingPathComponent("live/Data"))
            try rejects(UpdateBackupError.unexpected("Data"), "file in the way") { _ = try restore.mustStartOver() }
            try manager.removeItem(at: root.appendingPathComponent("live/Data"))
            try restore.recover(.original) { true }
            try require(!restore.mustStartOver() && restore.phase == .recovered, "recovered")
        }
        do {
            // What the apps had is not lost with a new restore either.
            let (root, _, _) = try changed()
            try require(!run(root, "start", killAt: -1), "prepared")
            try write("made later", root.appendingPathComponent("live/Tweaks/later"))
            try lose(root, ["live/Data", "restore/old/Groups"])
            let restore = try open(root)
            try restore.startOver(backup(root), current: identity(12), available: plenty) { true }
            try restore.undo { true }
            try require(String(contentsOf: root.appendingPathComponent("live/Tweaks/later"), encoding: .utf8) == "made later" && restore.phase == .undone, "undone")
            try require(restore.finish() == .incomplete && restore.isIncomplete, "not whole after the undo")
        }
        print("PASS: starting over from a backup")
    }

    // The folder that stays has lost something, or is only different. The other
    // copy must survive, whatever the user decides.
    static func losses() throws {
        let manager = FileManager.default, me = identity(12)
        func open(_ root: URL) throws -> UpdateRestore { try UpdateRestore(folder: root.appendingPathComponent("restore"), live: live(root)) }
        func content(_ root: URL) throws -> [String: String] {
            var result: [String: String] = [:]
            for case let path as String in manager.enumerator(atPath: root.path)! {
                let url = root.appendingPathComponent(path)
                var info = stat()
                guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
                result[path] = updateHex(SHA256.hash(data: try Data(contentsOf: url)))
            }
            return result
        }
        typealias Change = (URL) throws -> Void
        let damages: [(String, Change)] = [
            ("all but one file lost", { data in
                chmod(data.appendingPathComponent("A/locked").path, 0o700)
                for name in try manager.contentsOfDirectory(atPath: data.path) where name != "A" { try manager.removeItem(at: data.appendingPathComponent(name)) }
                for name in try manager.contentsOfDirectory(atPath: data.appendingPathComponent("A").path) where name != "empty" {
                    try manager.removeItem(at: data.appendingPathComponent("A/" + name))
                }
            }),
            ("one file shorter", { try Data("old".utf8).write(to: $0.appendingPathComponent("A/big")) }),
            ("one file is a link", { data in
                try manager.removeItem(at: data.appendingPathComponent("A/big"))
                try manager.createSymbolicLink(atPath: data.appendingPathComponent("A/big").path, withDestinationPath: "empty")
            }),
            ("everything is one link", { data in
                chmod(data.appendingPathComponent("A/locked").path, 0o700)
                for name in try manager.contentsOfDirectory(atPath: data.path) { try manager.removeItem(at: data.appendingPathComponent(name)) }
                try manager.createSymbolicLink(atPath: data.appendingPathComponent("A").path, withDestinationPath: "/")
            }),
            ("emptied", { data in
                chmod(data.appendingPathComponent("A/locked").path, 0o700)
                for name in try manager.contentsOfDirectory(atPath: data.path) { try manager.removeItem(at: data.appendingPathComponent(name)) }
            })
        ]
        for (damage, change) in damages {
            for (state, kept) in [("replaced", UpdateRestore.Copy.restored), ("undone", .original), ("recovered", .restored), ("recovered", .original)] {
                let name = "\(damage), \(state) \(kept)", (root, _, _) = try changed(), data = root.appendingPathComponent("live/Data")
                let restore = try open(root), other: UpdateRestore.Copy = kept == .original ? .restored : .original
                try begin(restore, root)
                if state != "replaced", kept == .original { try restore.undo { true } }
                if state == "recovered" {
                    // Put a stranger in place, and settle that first.
                    try manager.moveItem(at: data, to: root.appendingPathComponent("away"))
                    try write("stranger", data.appendingPathComponent("file"))
                    try manager.moveItem(at: data, to: root.appendingPathComponent("stranger"))
                    try manager.moveItem(at: root.appendingPathComponent("away"), to: data)
                    let spare = root.appendingPathComponent(kept == .original ? "restore/discarded/Groups" : "restore/old/Groups")
                    try manager.moveItem(at: spare, to: root.appendingPathComponent("away"))
                    try restore.recover(kept) { true }
                    try manager.moveItem(at: root.appendingPathComponent("away"), to: spare)
                }
                try require(restore.phase?.rawValue == state && restore.condition(kept) == .verified && restore.condition(other) == .verified, name + ": both whole")
                try change(data)
                let places = kept == .original ? "restore/discarded" : "restore/old", saved = try content(root.appendingPathComponent(places))
                try restore.resume()
                try require(restore.condition(kept) == .changed && restore.recoverable() == [other], name + ": the other one can be chosen")
                try rejects(UpdateBackupError.changed(kept.rawValue), name + ": taken without asking") { try restore.recover(kept) { true } }
                try require(restore.phase?.rawValue == state, name + ": nothing decided")

                // Going on with it anyway keeps the other copy, whole.
                try require(restore.finish() == .changed && restore.phase == nil && restore.needsItsBackup, name + ": finished")
                let aside = try require1(restore.setAside, name)
                func whole() throws -> Bool { try content(root.appendingPathComponent("restore/aside/" + aside)) == saved }
                try require(whole(), name + ": other copy kept")

                // Deleting it needs a whole backup, not only a wish.
                let good = root.appendingPathComponent("backup"), bad = root.appendingPathComponent("bad"), inside = root.appendingPathComponent("restore/aside/inside")
                try manager.copyItem(at: good, to: bad)
                try write("damage", bad.appendingPathComponent("data/Data/A/empty"))
                func refuses(_ error: UpdateBackupError, _ backup: URL, _ current: CopyIdentity = me) throws {
                    try rejects(error, "\(name): \(backup.lastPathComponent)") { try restore.deleteSetAside(backup: backup, current: current) }
                    try require(whole(), name + ": still there")
                }
                try refuses(.damaged("Data/A/empty"), bad)
                try refuses(.damaged("backup folder"), root.appendingPathComponent("nothing"))
                try refuses(.differentIdentity, good, identity(12, team: "OTHER"))
                try refuses(.differentIdentity, good, identity(12, bundles("com.other")))
                try manager.copyItem(at: good, to: root.appendingPathComponent("restore/inside"))
                try refuses(.unexpected("backup"), root.appendingPathComponent("restore/inside"))
                try manager.removeItem(at: root.appendingPathComponent("restore/inside"))
                // Another one: too old, newer, and newer without all of the data.
                func made(_ folder: String, at date: Date, _ sources: [UpdateBackup.Source]) throws -> URL {
                    let url = root.appendingPathComponent(folder)
                    _ = try UpdateBackup.create(sources, in: url, owner: me, now: date, available: plenty) { true }
                    return url
                }
                try refuses(.changed("backup"), made("older", at: now.addingTimeInterval(-1), sources(root)))
                try refuses(.changed("backup"), made("part", at: now.addingTimeInterval(1), Array(sources(root).prefix(1))))
                // Something in there that nobody wrote down.
                try manager.createDirectory(at: inside, withIntermediateDirectories: false)
                try refuses(.damaged("kept record"), good)
                try manager.removeItem(at: inside)
                // It has all the sources, but only what the apps have now. That can be the damage.
                try refuses(.changed("backup"), made("newer", at: now.addingTimeInterval(1), sources(root)))
                // The one of this restore has everything only if the copy came from it.
                if kept == .original {
                    try require(restore.deleteSetAside(backup: good, current: me) == [] && !restore.needsItsBackup, name + ": deleted with a whole backup")
                } else {
                    try refuses(.changed("backup"), good)
                    try deleteAll(restore, root, name)
                }
            }
        }
        do {
            // The original was damaged while it was aside. It is never called whole again.
            let (root, _, _) = try changed()
            var restore = try open(root)
            let big = root.appendingPathComponent("restore/old/Data/A/big")
            try begin(restore, root)
            try Data("damage".utf8).write(to: big)
            try rejects(UpdateBackupError.changed("original"), "undo to damaged data") { try restore.undo { true } }
            try require(restore.phase == .replaced && restore.recoverable().isEmpty, "nothing moved")
            try restore.undo(acceptingChanges: true) { true }
            try require(restore.phase == .undone && restore.finish() == .incomplete && restore.isIncomplete && restore.setAside.count == 1, "the restored copy is kept")
            // Not by the next restore either.
            let whole = restore.setAside
            try begin(restore, root)
            try restore.undo { true }
            try require(restore.condition(.original) == .incomplete && restore.finish() == .incomplete && restore.isIncomplete, "still incomplete")
            try require(Set(whole).isSubset(of: restore.setAside), "still kept")
            // A newer backup of it proves nothing.
            let newer = root.appendingPathComponent("newer")
            _ = try UpdateBackup.create(sources(root), in: newer, owner: me, now: now.addingTimeInterval(1), available: plenty) { true }
            try rejects(UpdateBackupError.changed("backup"), "backup of incomplete data") { try restore.deleteSetAside(backup: newer, current: me) }
            try restore.deleteSetAside(backup: root.appendingPathComponent("backup"), current: me)
            restore = try UpdateRestore(folder: folder(), live: live(root)) // Lets go of the lock.
            restore = try open(root)
            try require(restore.setAside.isEmpty && restore.isIncomplete && restore.needsItsBackup, "known after deleting")
            // Only a whole copy changes that. What is replaced now stays.
            try begin(restore, root)
            try require(restore.finish() == .verified && !restore.isIncomplete && restore.setAside.count == 1, "whole again")
            try manager.removeItem(at: root.appendingPathComponent("restore/kept.json"))
            restore = try UpdateRestore(folder: folder(), live: live(root)) // Lets go of the lock.
            restore = try open(root)
            try rejects(UpdateBackupError.damaged("kept record"), "unknown origin") { try restore.deleteSetAside(backup: root.appendingPathComponent("backup"), current: me) }
        }
        do {
            // Damaged between the decision and the deletion.
            let (root, _, current) = try changed()
            try require(!run(root, "start", killAt: -1) && run(root, "finish", killAt: 0), "killed while finishing")
            try Data("damage".utf8).write(to: root.appendingPathComponent("live/Data/A/big"))
            let restore = try open(root)
            try rejects(UpdateBackupError.changed("restored"), "deleting the last whole copy") { try restore.resume() }
            try require(restore.recoverable() == [.original] && !restore.mustStartOver(), "the original is whole")
            try restore.recover(.original) { true }
            try require(try picture(root) == undone(current) && restore.finish() == .verified, "original back")
        }
        do {
            // Links and other things in the original count as well.
            let (root, _, _) = try changed(), restore = try open(root), link = root.appendingPathComponent("live/Data/link").path
            try manager.createSymbolicLink(atPath: link, withDestinationPath: "A")
            try begin(restore, root)
            try restore.undo { true }
            try require(restore.condition(.original) == .verified, "same link")
            try manager.removeItem(atPath: link)
            try manager.createSymbolicLink(atPath: link, withDestinationPath: "B")
            try require(restore.condition(.original) == .changed, "other link")
            try restore.finish()
            try require(mkfifo(root.appendingPathComponent("live/Data/pipe").path, 0o600) == 0, "pipe")
            try begin(restore, root)
            try restore.undo { true }
            try require(restore.condition(.original) == .incomplete, "something that cannot be written down")
        }
        do {
            // An app is opened while the original is looked at.
            let (root, _, current) = try changed(), restore = try open(root)
            var asked = 0
            try rejects(UpdateBackupError.inUse, "opened meanwhile") { try begin(restore, root, isClosed: { asked += 1; return asked == 1 }) }
            try require(restore.phase == nil && picture(root) == undone(current), "nothing replaced")
        }
        print("PASS: partial losses")
    }

    // Deleting is stopped, or comes after other restores. It never goes on
    // because of something that was only true before.
    static func cleanups() throws {
        let manager = FileManager.default, me = identity(12), names = ["Data", "Groups", "Tweaks"]
        func open(_ root: URL) throws -> UpdateRestore { try UpdateRestore(folder: root.appendingPathComponent("restore"), live: live(root)) }
        func files(_ url: URL) throws -> [String: Data] {
            var result: [String: Data] = [:]
            for path in (try? manager.subpathsOfDirectory(atPath: url.path)) ?? [] {
                var info = stat()
                let file = url.appendingPathComponent(path)
                if lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG { result[path] = try Data(contentsOf: file) }
            }
            return result
        }
        func made(_ root: URL, _ name: String, _ sources: [UpdateBackup.Source]) throws -> URL {
            let url = root.appendingPathComponent(name)
            _ = try UpdateBackup.create(sources, in: url, owner: me, now: now.addingTimeInterval(9), available: plenty) { true }
            return url
        }
        func start(_ restore: UpdateRestore, _ backup: URL) throws { try restore.start(backup, current: me, available: plenty) { true } }
        func used(_ root: URL, _ text: String = "used") throws { try Data(text.utf8).write(to: root.appendingPathComponent("live/Data/A/big")) }

        // Stopped at every step of finishing. Then what stays is damaged. The
        // other copy is only deleted if what stays had all of it.
        for (undone, isCovered) in [(false, true), (true, true), (false, false), (true, false)] {
            var killAt = 0, refused = 0, wasAside = false
            while true {
                let root = isCovered ? try same() : try changed().root, other = root.appendingPathComponent(undone ? "restore/discarded" : "restore/old")
                try require(!run(root, "start", killAt: -1) && (!undone || !run(root, "undo", killAt: -1)), "prepared")
                let whole = try files(other), name = "finish stopped at \(killAt), undone: \(undone), covered: \(isCovered)"
                func aside(_ restore: UpdateRestore) throws -> Bool {
                    let kept = restore.setAside
                    return try kept.count == 1 && files(root.appendingPathComponent("restore/aside/" + kept[0])) == whole
                }
                guard try run(root, "finish", killAt: killAt) else {
                    let restore = try open(root)
                    try require(isCovered ? restore.setAside.isEmpty && !restore.needsItsBackup : aside(restore), name + ": finished")
                    break
                }
                killAt += 1
                let left = try files(other), folders = names.filter { manager.fileExists(atPath: other.appendingPathComponent($0).path) }
                if killAt % 2 == 0, !isCovered {
                    // Nothing is damaged.
                    let restore = try open(root)
                    try restore.resume()
                    try require(restore.phase == nil && aside(restore), name + ": kept")
                    continue
                }
                try used(root, "damage")
                let restore = try open(root)
                if folders.isEmpty {
                    try restore.resume()
                    try require(restore.phase == nil && (isCovered ? restore.setAside.isEmpty : aside(restore)), name + ": nothing left to lose")
                    wasAside = true
                    continue
                }
                refused += 1
                for _ in 0..<2 { try rejects(UpdateBackupError.changed(undone ? "original" : "restored"), name) { try restore.resume() } }
                try require(try files(other) == left, name + ": nothing more deleted")
                let copy: UpdateRestore.Copy = undone ? .restored : .original
                try require(restore.recoverable() == (folders == names ? [copy] : []), name + ": only a whole one is offered")
                if folders == names {
                    try require(left == whole, name + ": whole")
                    try restore.recover(copy) { true }
                    try require(restore.finish() == .verified && files(root.appendingPathComponent("live")) == whole, name + ": brought back")
                } else { try require(isCovered && restore.mustStartOver(), name + ": needs a backup") }
            }
            try require(refused >= (isCovered ? 3 : 1) && wasAside, "stopped at each kind of step")
        }

        // One file is all the difference.
        for (name, change) in [
            ("one file more", { try write("mine", $0.appendingPathComponent("Data/mine")) }), ("one other file", { try write("mine", $0.appendingPathComponent("Data/A/big")) }),
            ("one file with other rights", { chmod($0.appendingPathComponent("Data/A/big").path, 0o600) }), ("a link", { try manager.createSymbolicLink(atPath: $0.appendingPathComponent("Data/link").path, withDestinationPath: "A") }),
            ("a secret", { try write("mine", $0.appendingPathComponent("Data/a.p12")) }), ("an empty folder", { try manager.createDirectory(at: $0.appendingPathComponent("Data/none"), withIntermediateDirectories: false) })
        ] as [(String, (URL) throws -> Void)] {
            for isMissing in [false, true] {
                // Only the original has it, or only the backup. Links and secrets are never in a backup.
                if isMissing, name == "a link" || name == "a secret" { continue }
                let root = try same(), live = root.appendingPathComponent("live")
                if isMissing {
                    let copy = root.appendingPathComponent("copy")
                    try manager.copyItem(at: live, to: copy)
                    try change(copy)
                    try manager.removeItem(at: root.appendingPathComponent("backup"))
                    try manager.moveItem(at: made(root, "other", names.map { .init(name: $0, url: copy.appendingPathComponent($0)) }), to: root.appendingPathComponent("backup"))
                } else { try change(live) }
                let restore = try open(root)
                try begin(restore, root)
                if isMissing { try restore.undo { true } }
                let kept = try files(root.appendingPathComponent(isMissing ? "restore/discarded" : "restore/old"))
                try require(restore.finish() == .verified && restore.phase == nil, name + ": finished")
                try require(files(root.appendingPathComponent("restore/aside/" + require1(restore.setAside, name))) == kept, name + ": kept")
            }
        }

        do {
            // The source folder itself was made with other rights. It has nothing in it.
            let root = try same(), restore = try open(root)
            try manager.createDirectory(at: root.appendingPathComponent("live/Tweaks"), withIntermediateDirectories: true)
            chmod(root.appendingPathComponent("live/Tweaks").path, 0o755)
            try begin(restore, root)
            try require(restore.finish() == .verified && restore.setAside.isEmpty, "an empty source is no difference")
        }

        // Stopped while deleting what was put aside.
        do {
            var killAt = 0, sawPart = false
            while true {
                let (root, _, _) = try changed(), aside = root.appendingPathComponent("restore/aside")
                do {
                    let restore = try open(root)
                    try begin(restore, root)
                    try used(root)
                    try require(restore.finish() == .changed, "used")
                    for path in try manager.subpathsOfDirectory(atPath: aside.path) {
                        // A backup leaves these out.
                        let url = aside.appendingPathComponent(path)
                        var info = stat()
                        if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK || UpdateBackup.isSecret(url.lastPathComponent) { try manager.removeItem(at: url) }
                    }
                    try manager.moveItem(at: twin(root, require1(restore.setAside, "aside")), to: root.appendingPathComponent("whole"))
                }
                guard try run(root, "delete aside", killAt: killAt) else { break }
                killAt += 1
                let restore = try open(root), left = try files(aside), name = "deleting stopped at \(killAt)"
                try restore.resume()
                // The next restore cleans up as well, but not this.
                let earlier = restore.setAside
                try begin(restore, root)
                try require(restore.finish() == .verified && left.allSatisfy { try files(aside)[$0.key] == $0.value }, name + ": kept")
                // What this restore replaced goes first.
                for entry in Set(restore.setAside).subtracting(earlier) { try restore.deleteSetAside(backup: twin(root, entry), current: me) }
                let newer = try made(root, "newer", sources(root))
                if left.keys.contains(where: { $0.hasSuffix("added") || $0.hasSuffix("added.dylib") }) {
                    for backup in [newer, root.appendingPathComponent("backup")] { try rejects(UpdateBackupError.changed("backup"), name) { try restore.deleteSetAside(backup: backup, current: me) } }
                    sawPart = true
                }
                try require(files(aside) == left, name + ": still kept")
                try require(restore.deleteSetAside(backup: root.appendingPathComponent("whole"), current: me) == [] && !restore.needsItsBackup, name + ": goes on")
            }
            try require(killAt >= 4 && sawPart, "stopped while deleting what was aside")
        }

        // Later restores prove nothing about an older copy.
        do {
            let (root, _, _) = try changed(), first = root.appendingPathComponent("backup"), restore = try open(root)
            try begin(restore, root)
            try used(root)
            try require(restore.finish() == .changed, "used")
            let old = try require1(restore.setAside, "first"), place = root.appendingPathComponent("restore/aside/" + old), content = try files(place)
            func refuses(_ backup: URL, _ name: String) throws {
                try rejects(UpdateBackupError.changed("backup"), name) { try restore.deleteSetAside(backup: backup, current: me) }
                try require(files(place) == content, name + ": still there")
            }
            let part = try made(root, "part", Array(sources(root).prefix(1))), all = try made(root, "all", sources(root))
            for backup in [part, all] {
                try start(restore, backup)
                try require(restore.finish() == .verified && restore.setAside == [old], "whole again")
                try refuses(backup, "backup of a later restore: " + backup.lastPathComponent)
                try refuses(made(root, "after " + backup.lastPathComponent, sources(root)), "even newer")
            }
            // Two copies, and this backup has the files of the second one only.
            try start(restore, part)
            try used(root, "used again")
            try require(restore.finish() == .changed && restore.setAside.count == 2, "a second one")
            try require(restore.deleteSetAside(backup: part, current: me) == [old] && files(place) == content, "only the one that it has")
            try refuses(first, "the backup that took its place does not have its files")
            try deleteAll(restore, root, "the first one")
        }

        // Another backup is enough only if it has every file.
        do {
            for (name, change, isEnough) in [
                ("same files", { _ in }, true), ("one more file in the backup", { try write("more", $0.appendingPathComponent("Data/more")) }, true),
                ("one file is missing", { try manager.removeItem(at: $0.appendingPathComponent("Data/C/added")) }, false),
                ("one file is different, but as long", { try write("NEW", $0.appendingPathComponent("Data/C/added")) }, false),
                ("one file has other rights", { chmod($0.appendingPathComponent("Data/C/added").path, 0o600) }, false),
                ("one folder has other rights", { backup in
                    // Other than it was, whatever the umask made it.
                    let folder = backup.appendingPathComponent("Data/C").path
                    let mode = try manager.attributesOfItem(atPath: folder)[.posixPermissions] as! NSNumber
                    chmod(folder, mode.uint16Value & 0o777 == 0o700 ? 0o750 : 0o700)
                }, false),
                ("one folder was opened to delete it", { chmod($0.appendingPathComponent("Data/A/locked").path, 0o700) }, true),
                ("one file is elsewhere", { try manager.moveItem(at: $0.appendingPathComponent("Data/C/added"), to: $0.appendingPathComponent("Data/C/moved")) }, false)
            ] as [(String, (URL) throws -> Void, Bool)] {
                for extra in ["", "link", "secret"] where isEnough || extra.isEmpty {
                    let (root, _, _) = try changed(), restore = try open(root)
                    for name in names { try? manager.createDirectory(at: root.appendingPathComponent("live/" + name), withIntermediateDirectories: false) }
                    // A backup leaves these out, so they have to go first.
                    for path in try manager.subpathsOfDirectory(atPath: root.appendingPathComponent("live").path) {
                        let url = root.appendingPathComponent("live/" + path)
                        var info = stat()
                        if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK || UpdateBackup.isSecret(url.lastPathComponent) { try manager.removeItem(at: url) }
                    }
                    if extra == "link" { try manager.createSymbolicLink(atPath: root.appendingPathComponent("live/Data/link").path, withDestinationPath: "A") }
                    if extra == "secret" { try write("secret", root.appendingPathComponent("live/Data/a.p12")) }
                    try begin(restore, root)
                    try used(root)
                    try restore.finish()
                    let copy = root.appendingPathComponent("restore/aside").appendingPathComponent(try require1(restore.setAside, name)), before = try files(copy)
                    let twin = root.appendingPathComponent("twin")
                    try manager.copyItem(at: copy, to: twin)
                    try change(twin)
                    let backup = try made(root, "twin backup", names.map { .init(name: $0, url: twin.appendingPathComponent($0)) })
                    if isEnough, extra.isEmpty {
                        try require(restore.deleteSetAside(backup: backup, current: me) == [], name)
                    } else {
                        try rejects(UpdateBackupError.changed("backup"), name + " " + extra) { try restore.deleteSetAside(backup: backup, current: me) }
                        try require(files(copy) == before, name + ": kept")
                    }
                }
            }
        }

        // What is missing is known for every source.
        do {
            let (root, _, _) = try changed(), restore = try open(root)
            try begin(restore, root)
            try Data("damage".utf8).write(to: root.appendingPathComponent("restore/old/Data/A/big"))
            try restore.undo(acceptingChanges: true) { true }
            try require(restore.finish() == .incomplete, "damaged")
            let part = try made(root, "part", Array(sources(root).prefix(1)))
            try start(restore, part)
            try require(restore.finish() == .verified && restore.isIncomplete, "the other sources are still incomplete")
            // Now only this one is whole, so it can go like any other.
            let count = restore.setAside.count
            try start(restore, part)
            try require(restore.finish() == .verified && restore.setAside.count == count && restore.isIncomplete, "this one is not")
            try begin(restore, root)
            try require(restore.finish() == .verified && !restore.isIncomplete, "all of them are whole")
        }
        // Started over with a backup that does not have everything.
        do {
            let (root, _, _) = try changed(), restore = try open(root)
            let part = try made(root, "part", Array(sources(root).prefix(1)))
            try begin(restore, root)
            for path in ["restore/old", "live"] { try Data("damage".utf8).write(to: root.appendingPathComponent(path + "/Data/A/big")) }
            try manager.moveItem(at: root.appendingPathComponent("live/Groups"), to: root.appendingPathComponent("away"))
            try rejects(UpdateBackupError.unexpected("Groups"), "blocked") { try restore.resume() }
            try restore.startOver(part, current: me, available: plenty) { true }
            try require(restore.finish() == .verified && restore.isIncomplete, "the rest is still lost")
            let left = restore.setAside
            try rejects(UpdateBackupError.changed("backup"), "damaged data is kept as well") { try restore.deleteSetAside(backup: part, current: me) }
            try require(left.count == 2 && restore.setAside == left, "both of them")
            // A later restore of everything does not change that.
            try begin(restore, root)
            try restore.finish()
            try rejects(UpdateBackupError.changed("backup"), "later restore") { try restore.deleteSetAside(backup: part, current: me) }
            try require(Set(left).isSubset(of: restore.setAside) && !restore.isIncomplete, "still kept")
        }
        print("PASS: deleting copies")
    }

    static func require1(_ names: [String], _ name: String) throws -> String {
        try require(names.count == 1, name + ": one copy aside")
        return names[0]
    }

    static func restores() throws {
        func open(_ root: URL) throws -> UpdateRestore { try UpdateRestore(folder: root.appendingPathComponent("restore"), live: live(root)) }
        func left(_ root: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("restore").path).filter { $0 != "restore.lock" } }
        do {
            let (root, saved, current) = try changed()
            let restore = try open(root)
            try rejects(UpdateBackupError.busy, "second restore") { _ = try open(root) }
            for (name, error, body) in [
                ("other team", .differentIdentity, { try begin(restore, root, current: identity(12, team: "OTHER")) }),
                ("other app", .differentIdentity, { try begin(restore, root, current: identity(12, bundles("com.other.app"))) }),
                ("data from a newer app", .newerData, { try begin(restore, root, current: identity(10)) }),
                ("no space", .notEnoughSpace, { try begin(restore, root, available: UpdateBackup.spareBytes) }),
                ("open app", .inUse, { try begin(restore, root, isClosed: { false }) }),
                ("nothing to undo", .wrongStep, { try restore.undo { true } }), ("nothing to finish", .wrongStep, { try restore.finish() })
            ] as [(String, UpdateBackupError, () throws -> Void)] {
                try rejects(error, name, body)
                try require(try picture(root) == current && restore.phase == nil, name + ": data untouched")
            }
            try begin(restore, root)
            try require(try picture(root) == saved && restore.phase == .replaced, "restored")
            try rejects(UpdateBackupError.wrongStep, "restore over a restore") { try begin(restore, root) }
            try rejects(UpdateBackupError.inUse, "undo with an open app") { try restore.undo { false } }
            try restore.undo { true }
            try require(try picture(root) == undone(current) && restore.phase == .undone, "undone")
            try restore.finish()
            try begin(restore, root)
            try restore.finish()
            try require(try picture(root) == saved && left(root).sorted() == ["aside", "kept.json"] && restore.setAside.count == 2, "finished, and what each one replaced is kept")
        }
        do {
            let (root, _, current) = try changed()
            try Data("OLD".utf8).write(to: root.appendingPathComponent("backup/data/Groups/g/file"))
            let restore = try open(root)
            try rejects(UpdateBackupError.damaged("Groups/g/file"), "damaged backup") { try begin(restore, root) }
            try require(try picture(root) == current, "damaged backup changes nothing")
        }
        do {
            let (root, _, _) = try changed()
            try Data("{}".utf8).write(to: root.appendingPathComponent("restore/restore.json"))
            try rejects(UpdateBackupError.damaged("restore record"), "damaged record") { _ = try open(root) }
        }

        // Killed in the middle, and then something is not where it was left.
        // Nothing may be moved or deleted.
        func tree(_ root: URL) throws -> [String] {
            var result: [String] = []
            for name in ["live", "restore"] {
                let top = root.appendingPathComponent(name)
                result += FileManager.default.enumerator(atPath: top.path)!.compactMap { $0 as? String }.map { name + "/" + $0 }.sorted()
            }
            return result
        }
        let manager = FileManager.default
        for (name, action, killAt, what, change) in [
            ("missing copy", "start", 1, "Data", { try manager.moveItem(at: $0.appendingPathComponent("restore/new/Data"), to: $0.appendingPathComponent("away")) }),
            ("missing copy, one moved", "start", 2, "Data", { try manager.moveItem(at: $0.appendingPathComponent("restore/new/Data"), to: $0.appendingPathComponent("away")) }),
            ("other copy", "start", 1, "Data", {
                try manager.moveItem(at: $0.appendingPathComponent("restore/new/Data"), to: $0.appendingPathComponent("away"))
                try manager.createDirectory(at: $0.appendingPathComponent("restore/new/Data"), withIntermediateDirectories: false)
            }),
            ("second source is wrong", "start", 1, "Groups", { try manager.moveItem(at: $0.appendingPathComponent("restore/new/Groups"), to: $0.appendingPathComponent("away")) }),
            ("missing original", "start", 2, "Data", { try manager.moveItem(at: $0.appendingPathComponent("restore/old/Data"), to: $0.appendingPathComponent("away")) }),
            ("new data in the gap", "start", 2, "Data", { try manager.createDirectory(at: $0.appendingPathComponent("live/Data"), withIntermediateDirectories: false) }),
            ("live is a file", "start", 2, "Data", { try Data().write(to: $0.appendingPathComponent("live/Data")) }),
            ("other place", "start", 1, "Data", {
                try manager.moveItem(at: $0.appendingPathComponent("live"), to: $0.appendingPathComponent("away"))
                try manager.createDirectory(at: $0.appendingPathComponent("live"), withIntermediateDirectories: false)
                try manager.moveItem(at: $0.appendingPathComponent("away/Data"), to: $0.appendingPathComponent("live/Data"))
            }),
            ("undo without the original", "undo", 1, "Data", { try manager.moveItem(at: $0.appendingPathComponent("restore/old/Data"), to: $0.appendingPathComponent("away")) }),
            ("undo without the taken out copy", "undo", 1, "Data", { try manager.moveItem(at: $0.appendingPathComponent("restore/discarded/Data"), to: $0.appendingPathComponent("away")) })
        ] as [(String, String, Int, String, (URL) throws -> Void)] {
            let (root, _, _) = try changed()
            if action == "undo" { try require(!run(root, "start", killAt: -1), "prepared") }
            try require(run(root, action, killAt: killAt), name + ": killed")
            try change(root)
            let before = try tree(root), restore = try open(root), phase = restore.phase
            for _ in 0..<2 {
                try rejects(UpdateBackupError.unexpected(what), name) { try restore.resume() }
                try require(try tree(root) == before && restore.phase == phase, name + ": nothing touched")
            }
            if action == "start" {
                do { try restore.undo { true } } catch UpdateBackupError.unexpected { } // Whichever source comes first.
                try require(restore.phase == phase, name + ": undo refused")
            }
            try require(try tree(root) == before, name + ": undo touched nothing")
        }
        do {
            // The record names another list than the one it holds.
            let (root, _, _) = try changed(), file = root.appendingPathComponent("restore/restore.json")
            try require(run(root, "start", killAt: 1), "killed")
            let digest = try UpdateBackup.verify(root.appendingPathComponent("backup")).receipt.digest, text = try String(contentsOf: file, encoding: .utf8)
            try require(text.contains(digest), "digest is recorded")
            try Data(text.replacingOccurrences(of: digest, with: String(digest.reversed())).utf8).write(to: file)
            let before = try tree(root)
            try rejects(UpdateBackupError.damaged("restore record"), "other list") { _ = try open(root) }
            try require(try tree(root) == before, "nothing touched")
        }
        do {
            // A file where a data folder belongs.
            let (root, _, _) = try changed(), tweaks = root.appendingPathComponent("live/Tweaks"), restore = try open(root)
            try manager.removeItem(at: tweaks)
            try write("file", tweaks)
            try rejects(UpdateBackupError.unexpected("Tweaks"), "data is a file") { try begin(restore, root) }
            try require(String(contentsOf: tweaks, encoding: .utf8) == "file" && restore.phase == nil, "file untouched")
        }
        do {
            // Finished, but a copy is no longer what it was.
            let (root, _, _) = try changed(), restore = try open(root)
            try begin(restore, root)
            try manager.moveItem(at: root.appendingPathComponent("live/Data"), to: root.appendingPathComponent("away"))
            let before = try tree(root)
            try rejects(UpdateBackupError.unexpected("Data"), "deleting the original without a replacement") { try restore.finish() }
            try rejects(UpdateBackupError.unexpected("Data"), "undo without the restored data") { try restore.undo { true } }
            try require(try tree(root) == before && restore.phase == .replaced, "original kept")
            try manager.moveItem(at: root.appendingPathComponent("away"), to: root.appendingPathComponent("live/Data"))
            try restore.finish()
        }
        // Decided, then killed before the other copy was deleted. What stays must
        // still be there. The other copy may be gone in part.
        for keepsRestored in [true, false] {
            func killedWhileFinishing() throws -> (URL, [String: String]) {
                let (root, saved, current) = try changed()
                try require(!run(root, "start", killAt: -1) && (keepsRestored || !run(root, "undo", killAt: -1)) && run(root, "finish", killAt: 0), "killed while finishing")
                return (root, keepsRestored ? saved : undone(current))
            }
            let other = keepsRestored ? "restore/old/Data" : "restore/discarded/Data"
            for (name, change) in [
                ("missing", { try manager.moveItem(at: $0.appendingPathComponent("live/Data"), to: $0.appendingPathComponent("away")) }),
                ("replaced", {
                    try manager.moveItem(at: $0.appendingPathComponent("live/Data"), to: $0.appendingPathComponent("away"))
                    try manager.createDirectory(at: $0.appendingPathComponent("live/Data"), withIntermediateDirectories: false)
                }),
                ("swapped", {
                    try manager.moveItem(at: $0.appendingPathComponent("live/Data"), to: $0.appendingPathComponent("away"))
                    try manager.moveItem(at: $0.appendingPathComponent(other), to: $0.appendingPathComponent("live/Data"))
                }),
                ("other copy replaced", {
                    try manager.moveItem(at: $0.appendingPathComponent(other), to: $0.appendingPathComponent("away"))
                    try manager.createDirectory(at: $0.appendingPathComponent(other), withIntermediateDirectories: false)
                })
            ] as [(String, (URL) throws -> Void)] {
                let (root, _) = try killedWhileFinishing()
                try change(root)
                let before = try tree(root), restore = try open(root)
                try rejects(UpdateBackupError.unexpected("Data"), "kept data " + name) { try restore.resume() }
                try require(try tree(root) == before && restore.phase == .finished, name + ": nothing deleted")
            }
            let (root, result) = try killedWhileFinishing()
            chmod(root.appendingPathComponent(other + "/A/locked").path, 0o700)
            try manager.removeItem(at: root.appendingPathComponent(other))
            try open(root).resume()
            try require(try picture(root) == result && left(root).sorted() == ["aside", "kept.json"], "finishing goes on, with what is left")
        }
        do {
            // Before the decision the data is checked at every start as well.
            let (root, saved, current) = try changed()
            for action in ["start", "undo"] {
                try require(!run(root, action, killAt: -1), "prepared")
                try manager.moveItem(at: root.appendingPathComponent("live/Groups"), to: root.appendingPathComponent("away"))
                try rejects(UpdateBackupError.unexpected("Groups"), "missing after " + action) { try open(root).resume() }
                try manager.moveItem(at: root.appendingPathComponent("away"), to: root.appendingPathComponent("live/Groups"))
                try open(root).resume()
                try require(try picture(root) == (action == "start" ? saved : undone(current)), "in place after " + action)
            }
        }
        do {
            // The same folder under another name, next to where it was.
            let (root, _, _) = try changed()
            try require(run(root, "start", killAt: 1), "killed")
            for name in ["Tweaks2", "tweaks"] {
                try manager.moveItem(at: root.appendingPathComponent("live/Tweaks"), to: root.appendingPathComponent("live/" + name))
                var places = live(root)
                places["Tweaks"] = root.appendingPathComponent("live/" + name)
                let before = try tree(root)
                do {
                    let restore = try UpdateRestore(folder: root.appendingPathComponent("restore"), live: places)
                    try rejects(UpdateBackupError.unexpected("Tweaks"), "renamed to " + name) { try restore.resume() }
                }
                try require(try tree(root) == before, "nothing moved")
                try manager.moveItem(at: root.appendingPathComponent("live/" + name), to: root.appendingPathComponent("live/Tweaks"))
            }
            // The app fills a folder that the backup did not have, before the user decides.
            let restore = try open(root)
            try restore.resume()
            try write("made by the app", root.appendingPathComponent("live/Tweaks/new"))
            try restore.resume()
            try require(restore.finish() == .changed && restore.setAside.count == 1, "the original stays as well")
            try require(String(contentsOf: root.appendingPathComponent("live/Tweaks/new"), encoding: .utf8) == "made by the app", "new data kept")
        }
        do {
            // A record that leaves out a source, or has another decision than its step.
            for (name, from, to) in [("source left out", "\"name\":\"Tweaks\"", "\"name\":\"Groups\""), ("no decision", "\"phase\":\"replacing\"", "\"phase\":\"finished\""),
                                     ("early decision", "\"phase\":\"replacing\"", "\"phase\":\"replacing\",\"kept\":2"),
                                     ("unknown decision", "\"phase\":\"replacing\"", "\"phase\":\"finished\",\"kept\":1")] {
                let (root, _, _) = try changed(), file = root.appendingPathComponent("restore/restore.json")
                try require(run(root, "start", killAt: 1), "killed")
                let text = try String(contentsOf: file, encoding: .utf8)
                try require(text.contains(from), from)
                try Data(text.replacingOccurrences(of: from, with: to).utf8).write(to: file)
                try rejects(UpdateBackupError.damaged("restore record"), name) { _ = try open(root) }
            }
        }
        do {
            // The restored data was damaged on the way. It never counts as restored, but can be undone.
            let (root, _, current) = try changed()
            try require(run(root, "start", killAt: 1), "killed")
            try write("bad", root.appendingPathComponent("restore/new/Data/A/empty"))
            let restore = try open(root)
            try rejects(UpdateBackupError.damaged("Data/A/empty"), "damaged copy") { try restore.resume() }
            try rejects(UpdateBackupError.wrongStep, "finishing damaged data") { try restore.finish() }
            try restore.undo { true }
            try require(try picture(root) == undone(current), "damaged copy undone")
            try restore.finish()
            try require(try picture(root) == undone(current) && left(root).sorted() == ["aside", "kept.json"], "original in place, and the damaged copy is kept")
        }
        do {
            // The record is lost while the original is still aside.
            let (root, _, _) = try changed()
            try require(run(root, "start", killAt: 2), "killed")
            try manager.removeItem(at: root.appendingPathComponent("restore/restore.json"))
            let before = try tree(root), restore = try open(root)
            try rejects(UpdateBackupError.unexpected("old"), "lost record") { try restore.resume() }
            try rejects(UpdateBackupError.unexpected("old"), "lost record, new restore") { try begin(restore, root) }
            try require(try tree(root) == before, "original kept")
        }
        do {
            // Folders reached through a link that is not the system's.
            let (root, _, current) = try changed(), link = try folder().appendingPathComponent("link")
            try manager.createSymbolicLink(at: link, withDestinationURL: root)
            if geteuid() != 0 {
                try rejects(UpdateBackupError.unreadable("restore folder"), "restore through a link") { _ = try open(link) }
                try rejects(UpdateBackupError.damaged("backup folder"), "backup through a link") { _ = try UpdateBackup.verify(link.appendingPathComponent("backup")) }
                try rejects(UpdateBackupError.unreadable("backup folder"), "backup into a link") { _ = try back(link, "b1") }
                try rejects(UpdateBackupError.unreadable("Data"), "data through a link") {
                    _ = try UpdateBackup.create(sources(link), in: root.appendingPathComponent("b1"), owner: identity(11), now: now, available: plenty) { true }
                }
                let restore = try UpdateRestore(folder: root.appendingPathComponent("restore"), live: live(link))
                try rejects(UpdateBackupError.unreadable("Data"), "restore into a link") { try begin(restore, root) }
                try require(try picture(root) == current, "nothing restored")
            }
        }

        // Saved, but the folder cannot be flushed. Memory must not fall behind
        // the file. An administrator can always flush, so nothing fails there.
        do {
            let (root, saved, _) = try changed(), place = root.appendingPathComponent("restore")
            let restore = try open(root)
            do {
                try begin(restore, root, isClosed: { chmod(place.path, 0o300) == 0 })
            } catch is UpdateFile.Unusable {
                try require(restore.phase == .replacing, "the saved step counts")
                try rejects(UpdateBackupError.wrongStep, "starting over") { try begin(restore, root) }
            }
            try require(chmod(place.path, 0o700) == 0, "mode")
            try restore.resume()
            try require(try picture(root) == saved && restore.phase == .replaced, "continued")
            try require(chmod(place.path, 0o300) == 0, "mode")
            do { try restore.finish() } catch is UpdateFile.Unusable {}
            try require(chmod(place.path, 0o700) == 0, "mode")
            try restore.resume()
            try require(try picture(root) == saved && left(root).sorted() == ["aside", "kept.json"] && restore.phase == nil, "finished later")

        }

        // Killed after every step, then again while recovering.
        for action in ["start", "undo", "finish"] {
            var step = 0
            while true {
                let (root, saved, current) = try changed()
                if action != "start" { try require(!run(root, "start", killAt: -1), "prepared") }
                guard try run(root, action, killAt: step) else { break }
                _ = try run(root, "resume", killAt: step % 3)
                let restore = try open(root)
                try restore.resume()
                let result = try picture(root), name = "\(action) killed after step \(step)"
                switch restore.phase {
                case .replaced: try require(result == saved && action != "finish", name + ": restored")
                case .undone: try require(result == undone(current) && action == "undo", name + ": undone")
                case nil:
                    try require(result == (action == "finish" ? saved : current), name + ": unchanged")
                    try require(try left(root).sorted() == (action == "finish" ? ["aside", "kept.json"] : []), name + ": cleaned up")
                default: throw Failure.assertion(name)
                }
                step += 1
            }
            try require(step >= (action == "finish" ? 1 : 6), "\(action): steps were reached")
            print("PASS: \(action) killed after each of \(step) steps")
        }
    }
}
