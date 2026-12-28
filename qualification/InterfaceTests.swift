import Foundation

@main
struct InterfaceTests {
    enum Failure: Error { case assertion(String) }
    static func require(_ condition: Bool, _ name: String) throws {
        guard condition else { throw Failure.assertion(name) }
        print("PASS: " + name)
    }

    static func tabs() throws {
        func arrange(_ present: [String], saved: [String]) -> [String] {
            let standard = LCTabOrdering.standard(addOns: present)
            return LCTabOrdering.arrange(standard.filter(present.contains), saved: saved)
        }
        let five = ["settings", "tweaks", "renewal", "repos", "apps"]
        try require(arrange(five, saved: []) == LCTabOrdering.builtIn, "five tabs in standard order")
        try require(arrange(["sources", "apps", "renewal", "tweaks", "settings"], saved: [])
                    == ["apps", "sources", "renewal", "tweaks", "settings"], "Sources stands where Repos will be")
        try require(arrange(five + ["sources"], saved: []) == ["apps", "repos", "sources", "renewal", "tweaks", "settings"], "AddOn tab follows Repos")
        let custom = ["settings", "renewal", "tweaks", "repos", "apps"]
        try require(arrange(five, saved: custom) == custom, "saved order kept")
        try require(arrange(five, saved: ["tweaks", "apps", "renewal", "settings"])
                    == ["tweaks", "apps", "repos", "renewal", "settings"], "new tab joins a saved order after Apps, not after Settings")
        try require(arrange(five, saved: ["settings"]) == ["apps", "repos", "renewal", "tweaks", "settings"], "tabs without a saved neighbour come first")
        try require(arrange(["apps", "settings"], saved: ["gone", "settings", "settings", "apps"]) == ["settings", "apps"], "absent and repeated tags ignored")
        for saved in [[], custom, ["sources"], ["renewal", "renewal"]] {
            let result = arrange(five + ["sources"], saved: saved)
            try require(Set(result) == Set(five + ["sources"]) && result.count == 6, "every tab appears once \(saved)")
        }
    }

    static func renewal() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func text(_ left: TimeInterval?) -> String { LCExpiryState.describe(expiry: left.map(now.addingTimeInterval), now: now) }
        func state(_ left: TimeInterval?) -> LCExpiryState { LCExpiryState(expiry: left.map(now.addingTimeInterval), now: now) }
        for (left, expectedState, expectedText) in [
            (nil, .unknown, "No expiry reported"),
            (-5, .expired, "Reported expired"),
            (0, .expired, "Reported expired"),
            (1, .soon, "Expires in less than an hour"),
            (3_600, .soon, "Expires in 1 hour"),
            (7_200, .soon, "Expires in 2 hours"),
            (172_799, .soon, "Expires in 47 hours"),
            (172_800, .soon, "Expires in 2 days"),
            (172_801, .later, "Expires in 2 days"),
            (604_799, .later, "Expires in 6 days"),
            (1e30, .later, "Expires in 100000 days")
        ] as [(TimeInterval?, LCExpiryState, String)] {
            try require(state(left) == expectedState && text(left) == expectedText, "expiry \(left.map { String($0) } ?? "missing")")
        }
        func app(_ id: String, _ left: TimeInterval?, active: Bool = true) -> ContinuumDashboardSnapshot.App {
            .init(id: id, name: id, active: active, reportedExpiry: left.map(now.addingTimeInterval), renewal: .automatic)
        }
        let snapshot = ContinuumDashboardSnapshot.make(apps: [app("late", 900_000), app("soon", 5), app("gone", -5),
                                                              app("off", -5, active: false), app("undated", nil)], records: [], now: now)
        try require(snapshot.expiringApps(now: now).map(\.id) == ["gone", "soon"], "warning counts active expiring apps only")
        try require(!snapshot.isStale(now: now.addingTimeInterval(86_400)) && snapshot.isStale(now: now.addingTimeInterval(86_401)), "day-old list is stale")
        func summary(_ good: Int, _ bad: Int, _ none: Int) -> String {
            ContinuumDashboardSnapshot.HistoryEntry(id: UUID(), startedAt: now, succeeded: good, failed: bad, noResult: none).summary
        }
        try require(summary(2, 1, 3) == "2 reported renewed, 1 failed, 3 with no result", "mixed history entry")
        try require(summary(0, 0, 1) == "1 with no result", "interrupted entry claims nothing else")
    }

    static func sources() throws {
        let replace = LCTabOrdering.replacingSources
        try require(replace(["apps", "sources", "settings"]) == ["apps", "repos", "settings"], "Repos takes the saved place of Sources")
        try require(replace(["repos", "apps", "sources"]) == ["repos", "apps"], "a saved Repos place wins")
        try require(replace(replace(["sources"])) == ["repos"] && replace(["apps"]) == ["apps"] && replace([]) == [], "repeating the change does nothing")

        func address(_ link: String) -> String? { URL(string: link).flatMap(LCRepositoryLink.address) }
        try require(address("livecontainer://source?url=https://example.com/apps.json") == "https://example.com/apps.json", "existing repository link")
        try require(address("livecontainer://SOURCE?x=1&url=https%3A%2F%2Fexample.com%2Fa%3Fb%3D1%26c%3D2") == "https://example.com/a?b=1&c=2", "encoded address kept whole")
        for link in ["livecontainer://source", "livecontainer://source?url=", "livecontainer://source?url=%20", "livecontainer://install?url=https://example.com",
                     "livecontainer://source?url=" + String(repeating: "a", count: 2049)] {
            try require(address(link) == nil, "rejected link \(link.prefix(48))")
        }
    }

    static func imports(_ root: URL) throws {
        let fm = FileManager.default
        let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" // SHA-256 of "abc"
        func file(_ name: String = "app.ipa", _ text: String = "abc") throws -> URL {
            let url = root.appendingPathComponent(name)
            try? fm.removeItem(at: url)
            try Data(text.utf8).write(to: url)
            return url
        }
        func rejects(_ url: URL, _ hash: String, _ expected: LCRepositoryPackage.ImportError, _ name: String) throws {
            do { _ = try LCRepositoryPackage(file: url, sha256: hash).claim(in: root) } catch let error as LCRepositoryPackage.ImportError {
                return try require(error == expected, name)
            }
            throw Failure.assertion(name)
        }
        // Folders of claims that still exist. "folder.ipa" below is not one.
        func claims() -> Int { (try? fm.contentsOfDirectory(atPath: root.path))?.filter { UUID(uuidString: $0) != nil }.count ?? 0 }

        let original = try file()
        let claimed = try LCRepositoryPackage(file: original, sha256: digest).claim(in: root)
        try require(try Data(contentsOf: claimed) == Data("abc".utf8) && claimed.pathExtension == "ipa", "verified bytes accepted")
        try require(!fm.fileExists(atPath: original.path), "sender no longer holds the file")
        try rejects(original, digest, .unreadable, "same package cannot be imported twice")
        let second = try LCRepositoryPackage(file: file("App.TIPA"), sha256: digest.uppercased()).claim(in: root)
        try require(try claims() == 2 && Data(contentsOf: claimed) == Data("abc".utf8) && Data(contentsOf: second) == Data("abc".utf8),
                    "claims do not remove each other's files")

        try rejects(file("app.ipa", "abd"), digest, .changed, "changed file rejected")
        try require(claims() == 2 && fm.fileExists(atPath: claimed.path), "only the rejected file deleted")
        try rejects(URL(string: "https://example.com/app.ipa")!, digest, .notLocalPackage, "remote address rejected")
        try rejects(file("app.deb"), digest, .notLocalPackage, "other package type rejected")
        let unchecked = try file()
        for hash in ["", String(digest.dropLast()), String(digest.dropLast()) + "g", digest + "0"] {
            try rejects(unchecked, hash, .notLocalPackage, "malformed hash rejected")
        }
        try require(fm.fileExists(atPath: unchecked.path), "file kept when the request is malformed")
        try fm.linkItem(at: unchecked, to: root.appendingPathComponent("second"))
        try rejects(unchecked, digest, .unreadable, "hard-linked file rejected")
        let link = root.appendingPathComponent("link.ipa")
        try fm.createSymbolicLink(at: link, withDestinationURL: try file("target"))
        try rejects(link, digest, .unreadable, "symbolic link rejected")
        try require(fm.fileExists(atPath: root.appendingPathComponent("target").path), "link target untouched")
        let folder = root.appendingPathComponent("folder.ipa")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try rejects(folder, digest, .unreadable, "folder rejected")

        try require(claims() == 2, "no rejected claim leaves files or deletes others")

        // Larger than one read.
        let large = root.appendingPathComponent("large.ipa")
        try Data(repeating: 0x61, count: 3 << 20).write(to: large)
        let expected = CommandLine.arguments[2]
        _ = try LCRepositoryPackage(file: large, sha256: expected).claim(in: root)
        print("PASS: large file")
    }

    static func appFiles(_ root: URL) throws {
        let fm = FileManager.default
        func app(_ path: String, _ text: String) throws -> URL {
            let url = root.appendingPathComponent(path, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url.appendingPathComponent("version"))
            return url
        }
        func version(_ url: URL) -> String? { (try? Data(contentsOf: url.appendingPathComponent("version"))).map { String(decoding: $0, as: UTF8.self) } }
        func fails(_ body: () throws -> Void) -> Bool { do { try body(); return false } catch { return true } }

        // One install at a time, each with its own files.
        let first = try LCInstallAttempt.begin(in: root)
        try Data("abc".utf8).write(to: first.folder.appendingPathComponent("package.ipa"))
        try require(fails { _ = try LCInstallAttempt.begin(in: root) }, "second install refused")
        try require(fm.fileExists(atPath: first.folder.appendingPathComponent("package.ipa").path), "active files kept")
        let work = try LCAppFileChange.workFolder(in: root)
        first.finish()
        try require(!fm.fileExists(atPath: first.folder.path) && fm.fileExists(atPath: work.path), "only its own files removed")
        let next = try LCInstallAttempt.begin(in: root)
        first.finish()
        try require(fails { _ = try LCInstallAttempt.begin(in: root) } && fm.fileExists(atPath: next.folder.path), "a late finish does not end the next install")
        next.finish()
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -90_000)], ofItemAtPath: work.path)
        let recent = try LCAppFileChange.workFolder(in: root)
        _ = try LCAppFileChange.workFolder(in: root)
        try require(!fm.fileExists(atPath: work.path) && fm.fileExists(atPath: recent.path), "only old leftovers removed")

        // Replacing swaps the whole app or leaves the installed one.
        let old = try app("Applications/a.app", "old"), new = try app("staged/a.app", "new")
        try LCAppFileChange.replace(old, with: new)
        try require(version(old) == "new" && version(new) == "old", "swapped")
        try require(fails { try LCAppFileChange.replace(old, with: root.appendingPathComponent("missing")) } && version(old) == "new", "missing new version")
        try fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: new)
        try require(fails { try LCAppFileChange.replace(old, with: root.appendingPathComponent("link")) } && version(old) == "new", "link rejected")

        // Removing takes everything or puts it all back.
        let data = try app("Data/a", "data")
        let folder = try LCAppFileChange.workFolder(in: root)
        try require(fails { try LCAppFileChange.remove([old, data, root.appendingPathComponent("missing")], into: folder) }, "failure reported")
        try require(try version(old) == "new" && version(data) == "data" && fm.contentsOfDirectory(atPath: folder.path).isEmpty, "all put back")
        try LCAppFileChange.remove([old, data], into: folder)
        try require(!fm.fileExists(atPath: old.path) && !fm.fileExists(atPath: data.path), "removed")
        print("PASS: install ownership and app file changes")
    }

    static func setup() throws {
        var state = LCSetup(hasSharedStorage: true, hasCertificate: false, skipsSigning: false, hasApps: false, hasTriedOpeningApp: false)
        func states() -> [LCSetup.State] { state.steps.map(state.state) }
        try require(state.steps == [.signing, .addApp, .openApp] && states() == [.next, .later, .later], "new installation")
        try require(state.progress == "0 of 3" && !state.isComplete, "nothing done")
        state.hasCertificate = true
        try require(states() == [.done, .next, .later] && state.progress == "1 of 3", "certificate imported")
        state.hasApps = true
        try require(states() == [.done, .done, .next], "app added")
        state.hasTriedOpeningApp = true
        try require(state.isComplete && state.progress == "Done", "complete")
        state.hasCertificate = false
        try require(states() == [.next, .done, .done] && state.progress == "2 of 3", "certificate removed later")
        state.skipsSigning = true
        try require(state.isComplete, "unsigned by choice")
        state.hasSharedStorage = false
        try require(state.steps.first == .storage && state.state(of: .storage) == .next && !state.isComplete, "missing storage comes first")

        func welcome(_ shown: Bool, _ primary: Bool, _ apps: Bool, _ busy: Bool) -> Bool {
            LCSetup.showsWelcome(alreadyShown: shown, isPrimary: primary, hasApps: apps, isBusy: busy)
        }
        try require(welcome(false, true, false, false), "new installation is welcomed")
        try require(!welcome(true, true, false, false) && !welcome(false, false, false, false)
                    && !welcome(false, true, true, false) && !welcome(false, true, false, true), "nobody else is")
        print("PASS: setup steps")
    }

    static func main() throws {
        try setup()
        try tabs()
        try renewal()
        try sources()
        try imports(URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
        try appFiles(URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).appendingPathComponent("files", isDirectory: true))
    }
}
