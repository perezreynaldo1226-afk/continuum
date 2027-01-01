// Sentinel: Continuum Next's own test app. It keeps one small file in its data, written the first time it opens and
// counted up every time after. If an install, renewal or update keeps the app's data, the first-opened date and the
// count carry on; if the data was lost, it starts again at 1. No network, no accounts, nothing else.

import SwiftUI

struct Sentinel: Codable {
    var firstOpened: Date
    var opens: Int
    var token: String
}

enum SentinelFile {
    static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("sentinel.json")
    }

    static func openOnce() -> Sentinel {
        var sentinel = (try? JSONDecoder().decode(Sentinel.self, from: Data(contentsOf: url)))
            ?? Sentinel(firstOpened: Date(), opens: 0, token: UUID().uuidString)
        sentinel.opens += 1
        if let data = try? JSONEncoder().encode(sentinel) { try? data.write(to: url, options: .atomic) }
        return sentinel
    }
}

@main
struct SentinelApp: App {
    @State private var sentinel = SentinelFile.openOnce()

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Text("Sentinel").font(.largeTitle.bold())
                Text(Bundle.main.bundleIdentifier ?? "?").font(.footnote.monospaced())
                Divider()
                Text("First opened \(sentinel.firstOpened.formatted(date: .abbreviated, time: .standard))")
                Text("Opened \(sentinel.opens) time\(sentinel.opens == 1 ? "" : "s")").font(.title2)
                Text("Data token \(sentinel.token.prefix(8))").font(.footnote.monospaced())
            }
            .padding()
        }
    }
}
