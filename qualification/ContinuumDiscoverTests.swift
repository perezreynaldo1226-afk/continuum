import Foundation

// Discover's rules, on the engine's real repository core and source item (cut from the patched LCReposView.swift by
// run_continuum_discover_tests.py), with the patched DiscoverWorld, DiscoverRecheck, DiscoverCatalogSelection and
// LCRepositoryImport. Synthetic catalogs only; nothing is fetched, downloaded or installed.

var failures = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok { print("PASS: \(what)") } else { failures += 1; print("FAIL (line \(line)): \(what)") }
}

let base = URL(string: "https://apps.example/source.json")!
let goodSum = String(repeating: "a", count: 64)
func catalog(identifier: String? = "example.source", name: String = "Example", version: String = "1.2", build: String? = "12",
             date: String = "2026-12-29", bundle: String = "com.example.atlas", sha: String? = goodSum) -> Data {
    var v: [String: Any] = ["version": version, "date": date, "downloadURL": "https://apps.example/atlas.ipa", "size": 1000]
    if let build { v["buildVersion"] = build }
    if let sha { v["sha256"] = sha }
    var source: [String: Any] = ["name": name, "apps": [[
        "name": "Atlas", "bundleIdentifier": bundle, "developerName": "Example Co", "subtitle": "Places", "versions": [v]]]]
    if let identifier { source["identifier"] = identifier }
    return try! JSONSerialization.data(withJSONObject: source)
}
func decoded(_ data: Data) -> ReposCatalogRecord { try! ReposCatalogDecoder.decode(from: data, baseURL: base) }
func item(_ c: ReposCatalogRecord?, loading: Bool = false, cached: Bool = false, error: String? = nil) -> LCReposViewModel.SourceItem {
    LCReposViewModel.SourceItem(rawStoredURL: base.absoluteString, url: base, isLoading: loading, source: c,
                                isShowingCachedData: cached, error: error)
}

@main struct ContinuumDiscoverTests {
    @MainActor static func main() {
        // The engine's decoder reads what Discover shows.
        let fresh = decoded(catalog())
        let atlas = fresh.apps[0]
        check(fresh.identifier == "example.source" && atlas.bundleIdentifier == "com.example.atlas", "decoded by the engine's decoder")
        check(atlas.latestVersion?.version == "1.2" && atlas.latestVersion?.buildVersion == "12", "latest version and build")
        let key = ReposURLValidator.canonicalSourceKey(base)
        check(item(fresh).id == key, "the engine's source item is keyed as Discover keys origins")
        // The engine's previewed admission compares a second decode of the same bytes with the shown catalog.
        check(decoded(catalog()) == fresh, "the same bytes decode to the same catalog")
        check(decoded(catalog(name: "Renamed")) != fresh && decoded(catalog(sha: String(repeating: "c", count: 64))) != fresh,
              "other bytes don't")

        let folder = ContinuumOrigins.key(path: "com.example.atlas.app", shared: false)
        let origin = LCRepositoryOrigin(source: key, sourceIdentifier: "example.source", sourceName: "Example", listing: "com.example.atlas",
                                        version: "1.2", build: "12", sha256: String(repeating: "b", count: 64))
        let record = ContinuumOrigins.Record(origin: origin, generation: "G1")
        let here = DiscoverInstalled(key: folder, generation: "G1")
        func rel(_ origins: [String: ContinuumOrigins.Record], _ installed: [DiscoverInstalled], latest: (String, String?)? = ("1.2", "12"),
                 sourceKey: String? = nil, identifier: String? = "example.source", name: String? = "Example",
                 listing: String = "com.example.atlas") -> DiscoverRelation {
            DiscoverWorld.relation(listing: listing, latest: latest.map { (version: $0.0, build: $0.1) }, sourceKey: sourceKey ?? key,
                                   sourceIdentifier: identifier, sourceName: name, origins: origins, installed: installed)
        }
        let mine = [folder: record]

        // Only a recorded origin of this very installation relates an app to a listing.
        check(rel([:], [here]) == .get, "an app with the listing's bundle identifier, but no origin, is Get")
        check(rel(mine, [here]) == .inLibrary(key: folder, version: "1.2"), "installed from it, same installation: In your Library")
        check(rel(mine, [DiscoverInstalled(key: folder, generation: "G2")]) == .get, "the folder now holds another installation: Get")
        check(rel(mine, [DiscoverInstalled(key: folder, generation: nil)]) == .get, "an installation without a generation: Get")
        check(rel([folder: ContinuumOrigins.Record(origin: origin, generation: "")], [DiscoverInstalled(key: folder, generation: "")]) == .get,
              "an empty generation never matches")
        // Interrupted replacement: the old record survived, the folder holds the new install's generation.
        check(rel(mine, [DiscoverInstalled(key: folder, generation: "G-new-same-second")]) == .get,
              "a replacement interrupted before its record: the old origin doesn't carry over, whatever the time")
        check(rel(mine, [DiscoverInstalled(key: ContinuumOrigins.key(path: "com.example.atlas.app", shared: true), generation: "G1")]) == .get,
              "the same folder name in the shared namespace is another folder")
        check(ContinuumOrigins.key(path: "x.app", shared: true) != ContinuumOrigins.key(path: "x.app", shared: false), "namespaces differ")
        check(rel(mine, [here, here]) == .get, "a folder that appears twice is no one's")
        check(rel(mine, []) == .get, "removed from the Library: Get")
        check(rel(mine, [here], sourceKey: "https://other.example/source.json") == .get, "the same listing in another source: Get")
        check(rel(mine, [here], listing: "com.example.other") == .get, "another listing of the same source: Get")
        let other = ContinuumOrigins.key(path: "a-second.app", shared: false)
        check(rel([folder: record, other: ContinuumOrigins.Record(origin: origin, generation: "G9")],
                  [here, DiscoverInstalled(key: other, generation: "G9")]) == .several, "two installed copies from one listing: neither is chosen")

        // Update only when the numbers say newer; anything else is a different version, never implied newer.
        check(rel(mine, [here], latest: ("1.3", "13")) == .update(key: folder, from: "1.2", to: "1.3"), "1.2 → 1.3: Update")
        check(rel(mine, [here], latest: ("1.1", "11")) == .different(key: folder, from: "1.2", to: "1.1"), "1.2 → 1.1: a different version, not an update")
        check(rel(mine, [here], latest: ("1.2", "14")) == .update(key: folder, from: "1.2", to: "1.2"), "the same version, a higher build: Update")
        check(rel(mine, [here], latest: ("1.2", "9")) == .different(key: folder, from: "1.2", to: "1.2"), "a lower build: different")
        check(rel(mine, [here], latest: ("1.2", nil)) == .different(key: folder, from: "1.2", to: "1.2"), "a build no longer given: different")
        check(rel(mine, [here], latest: ("1.3-beta", nil)) == .different(key: folder, from: "1.2", to: "1.3-beta"), "letters can't be ordered: different")
        check(rel(mine, [here], latest: nil) == .inLibrary(key: folder, version: "1.2"), "no installable version: In your Library")
        check(DiscoverWorld.order(installed: ("1.9", nil), listed: ("1.10", nil)) == .newer, "1.10 is newer than 1.9")
        check(DiscoverWorld.order(installed: ("1.2", nil), listed: ("1.2.1", nil)) == .newer, "1.2.1 is newer than 1.2")
        check(DiscoverWorld.order(installed: ("1.2", nil), listed: ("1.2.0", nil)) == .other, "1.2 and 1.2.0: not proven newer")
        check(DiscoverWorld.order(installed: ("2", nil), listed: ("10", nil)) == .newer, "numbers, not text: 10 after 2")
        for bad in ["", "1..2", ".1", "1.", "v1.2", "1.2 ", "1,2", "1234567890", "1.2.3.4.5.6.7.8.9", "١.٢"] {
            check(DiscoverWorld.numbers(bad) == nil, "\"\(bad)\" isn't a comparable version")
        }
        check(DiscoverWorld.numbers("01.2") == [1, 2], "leading zeros are still numbers")

        // The source describes itself differently: nothing is offered from it.
        check(rel(mine, [here], latest: ("1.3", "13"), identifier: "someone.else") == .paused(key: folder), "a changed source identifier pauses")
        check(rel(mine, [here], identifier: nil) == .paused(key: folder), "an identifier that went away pauses")
        check(rel(mine, [here], latest: ("1.3", "13"), name: "Someone Else") == .paused(key: folder),
              "the same identifier with another name pauses")
        let unnamed = LCRepositoryOrigin(source: key, sourceIdentifier: nil, sourceName: "Example", listing: "com.example.atlas",
                                         version: "1.2", build: "12", sha256: origin.sha256)
        check(rel([folder: ContinuumOrigins.Record(origin: unnamed, generation: "G1")], [here], identifier: nil, name: "Example")
              == .inLibrary(key: folder, version: "1.2"), "no identifier then or now, same name: as usual")
        check(rel([folder: ContinuumOrigins.Record(origin: unnamed, generation: "G1")], [here], identifier: nil, name: "Renamed")
              == .paused(key: folder), "no identifier then or now, another name: paused")
        let legacy = LCRepositoryOrigin(source: key, sourceIdentifier: "example.source", sourceName: nil, listing: "com.example.atlas",
                                        version: "1.2", build: "12", sha256: origin.sha256)
        check(rel([folder: ContinuumOrigins.Record(origin: legacy, generation: "G1")], [here]) == .paused(key: folder),
              "a record without the source's name is treated as changed")
        let oldJSON = try! JSONSerialization.data(withJSONObject: [folder: ["generation": "G1", "origin": [
            "source": key, "sourceIdentifier": "example.source", "listing": "com.example.atlas", "version": "1.2", "sha256": origin.sha256]]])
        let oldRecords = (try? JSONDecoder().decode([String: ContinuumOrigins.Record].self, from: oldJSON)) ?? [:]
        check(oldRecords[folder]?.origin.sourceName == nil && rel(oldRecords, [here]) == .paused(key: folder),
              "a stored record from before names were kept reads without one, and pauses")
        check(!DiscoverRelation.paused(key: folder).offersDownload && !DiscoverRelation.several.offersDownload &&
              !DiscoverRelation.inLibrary(key: folder, version: "1").offersDownload, "paused, several and installed offer no download")

        // At the tap: the exact reviewed listing, version and relation, against what the engine has now.
        let v = atlas.latestVersion!
        let reviewGet = DiscoverReviewed(sourceKey: key, sourceIdentifier: "example.source", sourceName: "Example", appID: atlas.id, listing: atlas.bundleIdentifier,
                                         version: v, relation: .get)
        let got = DiscoverRecheck.download(reviewGet, sources: [item(fresh)], origins: [:], installed: [])
        check(got == LCRepositoryOrigin(source: key, sourceIdentifier: "example.source", sourceName: "Example", listing: "com.example.atlas",
                                        version: "1.2", build: "12", sha256: ""), "unchanged: the origin of exactly what was reviewed, name included")
        check(DiscoverRecheck.download(reviewGet, sources: [], origins: [:], installed: []) == nil, "the source was removed: nothing")
        check(DiscoverRecheck.download(reviewGet, sources: [item(fresh), item(fresh)], origins: [:], installed: []) == nil, "the source twice: nothing")
        check(DiscoverRecheck.download(reviewGet, sources: [item(fresh, loading: true)], origins: [:], installed: []) == nil, "being read again: nothing")
        check(DiscoverRecheck.download(reviewGet, sources: [item(fresh, cached: true)], origins: [:], installed: []) == nil, "offline, showing the cache: nothing")
        check(DiscoverRecheck.download(reviewGet, sources: [item(fresh, error: "x")], origins: [:], installed: []) == nil, "a failed read: nothing")
        check(DiscoverRecheck.download(reviewGet, sources: [item(decoded(catalog(identifier: "someone.else")))], origins: [:], installed: []) == nil,
              "the source now describes itself differently: nothing")
        check(DiscoverRecheck.download(reviewGet, sources: [item(decoded(catalog(sha: String(repeating: "c", count: 64))))], origins: [:], installed: []) == nil,
              "the package's checksum changed: nothing")
        check(DiscoverRecheck.download(reviewGet, sources: [item(decoded(catalog(version: "1.3", build: "13")))], origins: [:], installed: []) == nil,
              "a newer version appeared: the reviewed one isn't swapped for it")
        check(DiscoverRecheck.download(reviewGet, sources: [item(decoded(catalog(bundle: "com.example.other")))], origins: [:], installed: []) == nil,
              "the listing changed: nothing")
        check(DiscoverRecheck.download(reviewGet, sources: [item(decoded(catalog(name: "Renamed")))], origins: [:], installed: []) == nil,
              "the source renamed itself, same identifier: nothing")
        check(DiscoverRecheck.download(reviewGet, sources: [item(fresh)], origins: mine, installed: [here]) == nil,
              "reviewed as Get, now installed from it: nothing")
        let invalid = decoded(catalog(sha: "nothex"))
        let reviewInvalid = DiscoverReviewed(sourceKey: key, sourceIdentifier: "example.source", sourceName: "Example", appID: invalid.apps[0].id,
                                             listing: "com.example.atlas", version: invalid.apps[0].latestVersion!, relation: .get)
        check(DiscoverRecheck.download(reviewInvalid, sources: [item(invalid)], origins: [:], installed: []) == nil, "an invalid checksum: nothing")
        // An update reviewed for one installed copy, which is replaced while the review is open.
        let newer = decoded(catalog(version: "1.3", build: "13"))
        let reviewUpdate = DiscoverReviewed(sourceKey: key, sourceIdentifier: "example.source", sourceName: "Example", appID: newer.apps[0].id, listing: "com.example.atlas",
                                            version: newer.apps[0].latestVersion!, relation: .update(key: folder, from: "1.2", to: "1.3"))
        check(DiscoverRecheck.download(reviewUpdate, sources: [item(newer)], origins: mine, installed: [here]) != nil, "the update, unchanged: allowed")
        check(DiscoverRecheck.download(reviewUpdate, sources: [item(newer)], origins: mine,
                                       installed: [DiscoverInstalled(key: folder, generation: "G2")]) == nil,
              "the same folder was replaced while reviewing: nothing")
        check(DiscoverRecheck.download(reviewUpdate, sources: [item(newer)], origins: [:], installed: [here]) == nil, "its origin was cleared: nothing")

        // Open: only the one installed copy that is still the installation from this listing.
        let shown = DiscoverRelation.inLibrary(key: folder, version: "1.2")
        check(DiscoverRecheck.openTarget(shown, sourceKey: key, appID: atlas.id, sources: [item(fresh)], origins: mine, installed: [here]) == folder,
              "open the installation from this listing")
        check(DiscoverRecheck.openTarget(shown, sourceKey: key, appID: atlas.id, sources: [item(fresh)], origins: mine,
                                         installed: [DiscoverInstalled(key: folder, generation: "G2")]) == nil, "the folder was reinstalled: not opened")
        check(DiscoverRecheck.openTarget(shown, sourceKey: key, appID: atlas.id, sources: [item(fresh)], origins: mine, installed: [here, here]) == nil,
              "two apps in one folder: not opened")
        check(DiscoverRecheck.openTarget(shown, sourceKey: key, appID: atlas.id, sources: [], origins: mine, installed: [here]) == nil,
              "the source was removed: not opened from Discover")
        check(DiscoverRecheck.openTarget(.get, sourceKey: key, appID: atlas.id, sources: [item(fresh)], origins: mine, installed: [here]) == nil,
              "shown as Get: nothing to open")
        check(DiscoverRecheck.openTarget(shown, sourceKey: key, appID: atlas.id, sources: [item(newer)], origins: mine, installed: [here]) == folder,
              "a newer version listed meanwhile: still the same installed copy")

        // The store: by folder, with its generation; a damaged one is nothing.
        let suite = "continuum.discover.tests.\(getpid())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ContinuumOrigins(defaults: defaults)
        check(store.all().isEmpty, "nothing recorded yet")
        store.record(origin, key: folder, generation: "G1")
        check(store.all() == mine, "recorded with its generation")
        store.forget(key: other)
        check(store.all().count == 1, "forgetting another folder keeps it")
        store.record(origin, key: folder, generation: "")
        check(store.all().isEmpty, "recording without a generation forgets instead")
        store.record(origin, key: folder, generation: "G1")
        store.forget(key: folder)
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
        check(decoded(catalog(date: "2026-12-29T10:00:00Z")).apps[0].latestVersion?.releaseDate != nil, "the engine reads the listing's date")

        // Search: name, subtitle, developer, source; case and spaces don't matter.
        check(DiscoverWorld.matches("  atl ", ["Atlas", nil]), "search by name")
        check(DiscoverWorld.matches("example co", ["Atlas", "Example Co"]), "search by developer")
        check(!DiscoverWorld.matches("zebra", ["Atlas", "Places", nil]), "no match")
        check(DiscoverWorld.matches("", []), "an empty search shows everything")

        if failures > 0 { print("\(failures) Discover test(s) failed"); exit(1) }
        print("All Continuum Discover tests passed.")
    }
}
