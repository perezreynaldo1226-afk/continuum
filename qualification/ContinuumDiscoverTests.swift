import Foundation

// Discover's rules, on the engine's real repository core (cut from the patched LCReposView.swift by
// run_continuum_discover_tests.py) and the patched DiscoverWorld.swift and LCRepositoryImport.swift.

var failures = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok { print("PASS: \(what)") } else { failures += 1; print("FAIL (line \(line)): \(what)") }
}

let base = URL(string: "https://apps.example/source.json")!
func catalog(identifier: String? = "example.source", version: String = "1.2", build: String? = "12", date: String = "2026-12-29",
             bundle: String = "com.example.atlas") -> Data {
    var source: [String: Any] = ["name": "Example", "apps": [[
        "name": "Atlas", "bundleIdentifier": bundle, "developerName": "Example Co", "subtitle": "Places",
        "versions": [["version": version, "date": date, "downloadURL": "https://apps.example/atlas.ipa", "size": 1000,
                      "sha256": String(repeating: "a", count: 64)].merging(build.map { ["buildVersion": $0] } ?? [:]) { a, _ in a }]
    ]]]
    if let identifier { source["identifier"] = identifier }
    return try! JSONSerialization.data(withJSONObject: source)
}

@main struct ContinuumDiscoverTests {
    static func main() {
        // The engine's decoder reads what Discover shows.
        let decoded = try! ReposCatalogDecoder.decode(from: catalog(), baseURL: base)
        let atlas = decoded.apps[0]
        check(decoded.identifier == "example.source" && atlas.bundleIdentifier == "com.example.atlas", "decoded by the engine's decoder")
        check(atlas.latestVersion?.version == "1.2" && atlas.latestVersion?.buildVersion == "12", "latest version and build")
        let key = ReposURLValidator.canonicalSourceKey(base)

        let installedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let origin = LCRepositoryOrigin(source: key, sourceIdentifier: "example.source", listing: "com.example.atlas",
                                        version: "1.2", build: "12", sha256: String(repeating: "b", count: 64))
        let record = ContinuumOrigins.Record(origin: origin, installedAt: installedAt)
        let here = DiscoverInstalled(path: "com.example.atlas.app", installedAt: installedAt)
        func rel(_ origins: [String: ContinuumOrigins.Record], _ installed: [DiscoverInstalled], latest: (String, String?)? = ("1.2", "12"),
                 sourceKey: String? = nil, identifier: String? = "example.source", listing: String = "com.example.atlas") -> DiscoverRelation {
            DiscoverWorld.relation(listing: listing, latest: latest.map { (version: $0.0, build: $0.1) }, sourceKey: sourceKey ?? key,
                                   sourceIdentifier: identifier, origins: origins, installed: installed)
        }

        // Only a recorded origin relates an app to a listing: never its folder name, bundle identifier or display name.
        check(rel([:], [here]) == .get, "an app with the listing's bundle identifier, but no origin, is Get")
        check(rel(["com.example.atlas.app": record], [here]) == .inLibrary(path: here.path, version: "1.2"), "installed from it: In your Library")
        check(rel(["com.example.atlas.app": record], [here], latest: ("1.3", "13")) == .update(path: here.path, from: "1.2", to: "1.3"),
              "a newer version in the listing: Update")
        check(rel(["com.example.atlas.app": record], [here], latest: ("1.2", "14")) == .update(path: here.path, from: "1.2", to: "1.2"),
              "the same version with another build: Update")
        check(rel(["com.example.atlas.app": record], [here], latest: ("1.2", nil)) == .update(path: here.path, from: "1.2", to: "1.2"),
              "a build that's no longer given counts as different")
        check(rel(["com.example.atlas.app": record], [here], latest: nil) == .inLibrary(path: here.path, version: "1.2"),
              "a listing with no installable version: still In your Library, no update")
        // Replaced in the same folder by any other install: a new installation date.
        check(rel(["com.example.atlas.app": record], [DiscoverInstalled(path: here.path, installedAt: installedAt.addingTimeInterval(60))]) == .get,
              "installed again from elsewhere: the origin no longer counts")
        check(rel(["com.example.atlas.app": record], [DiscoverInstalled(path: here.path, installedAt: nil)]) == .get, "no installation date: Get")
        check(rel(["com.example.atlas.app": record], [DiscoverInstalled(path: here.path, installedAt: installedAt.addingTimeInterval(0.4))])
              == .inLibrary(path: here.path, version: "1.2"), "the date as a plist keeps it, to the second")
        check(rel(["com.example.atlas.app": record], []) == .get, "removed from the Library: Get")
        check(rel(["com.example.atlas.app": record], [here], sourceKey: "https://other.example/source.json") == .get,
              "the same listing in another source is not the app's source")
        check(rel(["com.example.atlas.app": record], [here], listing: "com.example.other") == .get, "another listing of the same source: Get")
        // The source describes itself differently: no update from it.
        check(rel(["com.example.atlas.app": record], [here], latest: ("1.3", "13"), identifier: "someone.else") == .paused(path: here.path),
              "a changed source identifier pauses updates")
        check(rel(["com.example.atlas.app": record], [here], identifier: nil) == .paused(path: here.path), "an identifier that went away pauses")
        let noID = ContinuumOrigins.Record(origin: LCRepositoryOrigin(source: key, sourceIdentifier: nil, listing: "com.example.atlas",
                                                                      version: "1.2", build: "12", sha256: origin.sha256), installedAt: installedAt)
        check(rel(["com.example.atlas.app": noID], [here], identifier: "example.source") == .paused(path: here.path), "an identifier that appeared pauses")
        check(rel(["com.example.atlas.app": noID], [here], latest: ("1.3", nil), identifier: nil) == .update(path: here.path, from: "1.2", to: "1.3"),
              "no identifier then or now: updates as usual")
        // Two folders from one listing: always the same one.
        let second = DiscoverInstalled(path: "a-second.app", installedAt: installedAt)
        let two = ["com.example.atlas.app": record, "a-second.app": record]
        check(rel(two, [here, second]) == rel(two, [second, here]) && rel(two, [here, second]).path == "a-second.app", "two folders: the first by name")

        // The store: kept by folder, forgotten by folder, and a damaged one is nothing.
        let suite = "continuum.discover.tests.\(getpid())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ContinuumOrigins(defaults: defaults)
        check(store.all().isEmpty, "nothing recorded yet")
        store.record(origin, path: "com.example.atlas.app", installedAt: installedAt)
        check(store.all() == ["com.example.atlas.app": record], "recorded with its installation")
        store.forget(path: "elsewhere.app")
        check(store.all().count == 1, "forgetting another folder keeps it")
        store.forget(path: "com.example.atlas.app")
        check(store.all().isEmpty, "forgotten")
        defaults.set(Data("{".utf8), forKey: ContinuumOrigins.key)
        check(store.all().isEmpty, "a damaged record relates nothing")

        // The package carries its origin only when Discover gives one.
        let plain = LCRepositoryPackage(file: URL(fileURLWithPath: "/tmp/x.ipa"), sha256: origin.sha256)
        check(plain.origin == nil, "an import from elsewhere has no origin")
        check(plain != LCRepositoryPackage(file: plain.file, sha256: plain.sha256, origin: origin), "the origin is part of the package's identity")

        // New this week: by the listing's date, within a week, not far in the future.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        check(DiscoverWorld.isNew(now.addingTimeInterval(-2 * 86400), now: now), "two days ago is new")
        check(!DiscoverWorld.isNew(now.addingTimeInterval(-8 * 86400), now: now), "eight days ago isn't")
        check(DiscoverWorld.isNew(now.addingTimeInterval(3600), now: now), "an hour ahead of this clock still is")
        check(!DiscoverWorld.isNew(now.addingTimeInterval(3 * 86400), now: now), "days in the future aren't believed")
        check(!DiscoverWorld.isNew(nil, now: now), "no date is never new")
        let dated = try! ReposCatalogDecoder.decode(from: catalog(date: "2026-12-29T10:00:00Z"), baseURL: base)
        check(dated.apps[0].latestVersion?.releaseDate != nil, "the engine reads the listing's date")

        // Search: name, subtitle, developer, source; case and spaces don't matter.
        check(DiscoverWorld.matches("  atl ", ["Atlas", nil]), "search by name")
        check(DiscoverWorld.matches("example co", ["Atlas", "Example Co"]), "search by developer")
        check(!DiscoverWorld.matches("zebra", ["Atlas", "Places", nil]), "no match")
        check(DiscoverWorld.matches("", []), "an empty search shows everything")

        if failures > 0 { print("\(failures) Discover test(s) failed"); exit(1) }
        print("All Continuum Discover tests passed.")
    }
}
