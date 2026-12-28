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
        func leftovers() -> [String] { (try? fm.contentsOfDirectory(atPath: root.appendingPathComponent("ContinuumImport").path)) ?? [] }

        let original = try file()
        let claimed = try LCRepositoryPackage(file: original, sha256: digest).claim(in: root)
        try require(try Data(contentsOf: claimed) == Data("abc".utf8) && claimed.pathExtension == "ipa", "verified bytes accepted")
        try require(!fm.fileExists(atPath: original.path), "sender no longer holds the file")
        try rejects(original, digest, .unreadable, "same package cannot be imported twice")
        _ = try LCRepositoryPackage(file: file("App.TIPA"), sha256: digest.uppercased()).claim(in: root)
        try require(leftovers().count == 1, "interrupted import removed by the next one")

        try rejects(file("app.ipa", "abd"), digest, .changed, "changed file rejected")
        try require(leftovers().isEmpty, "rejected file deleted")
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

        // Larger than one read.
        let large = root.appendingPathComponent("large.ipa")
        try Data(repeating: 0x61, count: 3 << 20).write(to: large)
        let expected = CommandLine.arguments[2]
        _ = try LCRepositoryPackage(file: large, sha256: expected).claim(in: root)
        print("PASS: large file")
    }

    static func main() throws {
        try tabs()
        try renewal()
        try sources()
        try imports(URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
    }
}
