import Foundation

// Compile against the real engine Repos core/model and DiscoverCatalogSelection.
// No calls to the network, defaults, downloader, or device.
@main struct DiscoverCatalogSelectionTests {
    @MainActor static func main() throws {
        let one = URL(string: "https://one.example/catalog.json")!
        let two = URL(string: "https://two.example/catalog.json")!
        let digest = String(repeating: "a", count: 64)
        let raw = """
        {"name":"One","apps":[{"name":"Notes","bundleIdentifier":"org.example.notes",
         "versions":[{"version":"1.0","downloadURL":"https://one.example/notes.ipa","sha256":"\(digest)"}]}]}
        """
        func catalog(_ url: URL, _ json: String) throws -> ReposCatalogRecord {
            try ReposCatalogDecoder.decode(from: Data(json.utf8), baseURL: url)
        }
        let source = try catalog(one, raw)
        let other = try catalog(two, raw)
        let app = source.apps[0]
        let version = app.versions[0]
        typealias Item = LCReposViewModel.SourceItem
        let good = Item(rawStoredURL: one.absoluteString, url: one, source: source)
        let sameBundleElsewhere = Item(rawStoredURL: two.absoluteString, url: two, source: other)
        let selection = DiscoverPackageSelection(sourceID: good.id, appID: app.id, version: version)
        func check(_ items: [Item], expected: Bool) {
            precondition((DiscoverCatalogSelection.resolve(selection, in: items) == version) == expected)
        }
        check([good], expected: true)
        check([sameBundleElsewhere, good], expected: true)
        check([sameBundleElsewhere], expected: false)
        check([], expected: false)
        check([good, good], expected: false)
        var loading = good; loading.isLoading = true
        check([loading], expected: false)
        var cached = good; cached.isShowingCachedData = true
        check([cached], expected: false)
        var failed = good; failed.error = "Unavailable"
        check([failed], expected: false)
        var swapped = good; swapped.source = other
        check([swapped], expected: false)
        var changed = good
        changed.source = try catalog(one, raw.replacingOccurrences(of: digest, with: String(repeating: "b", count: 64)))
        precondition(changed.source?.apps[0].versions[0].id == version.id)
        check([changed], expected: false)
        print("Discover source-qualified selection fixtures passed")
    }
}
