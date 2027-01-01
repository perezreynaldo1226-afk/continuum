// Sentinel: Continuum Next's own test app. It keeps one small file in its data, written the first time it opens and
// counted up every time after. If an install, renewal or update keeps the app's data, the first-opened date and the
// count carry on; if the data was lost, it starts again at 1. No network, no accounts, nothing else.

import SwiftUI
import CryptoKit

struct Sentinel: Codable {
    var firstOpened: Date
    var opens: Int
    var token: String
}

enum SentinelFile {
    static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("sentinel.json")
    }

    private static var evidenceURL: URL { url.deletingLastPathComponent().appendingPathComponent("sentinel-evidence.json") }

    private struct Evidence: Codable {
        let schema: Int
        let identifier: String
        let version: String
        let build: String
        let executableSHA256: String
        let profileSHA256: String
        let token: String
        let opens: Int
    }

    private static func digest(_ file: URL, limit: Int) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var total = 0
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            guard chunk.count <= limit - total else { throw CocoaError(.fileReadTooLarge) }
            hash.update(data: chunk)
            total += chunk.count
        }
        guard total > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func writeEvidence(_ sentinel: Sentinel) throws {
        let bundle = Bundle.main
        guard let identifier = bundle.bundleIdentifier, let executable = bundle.executableURL,
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let evidence = Evidence(schema: 1, identifier: identifier, version: version, build: build,
                                executableSHA256: try digest(executable, limit: 64 * 1024 * 1024),
                                profileSHA256: try digest(bundle.bundleURL.appendingPathComponent("embedded.mobileprovision"), limit: 4 * 1024 * 1024),
                                token: sentinel.token, opens: sentinel.opens)
        try JSONEncoder().encode(evidence).write(to: evidenceURL, options: .atomic)
    }

    static func openOnce() -> Sentinel {
        var sentinel = (try? JSONDecoder().decode(Sentinel.self, from: Data(contentsOf: url)))
            ?? Sentinel(firstOpened: Date(), opens: 0, token: UUID().uuidString)
        sentinel.opens += 1
        do {
            try JSONEncoder().encode(sentinel).write(to: url, options: .atomic)
            try writeEvidence(sentinel)
        } catch {
            // Do not leave an old evidence record looking current if this launch failed.
            try? FileManager.default.removeItem(at: evidenceURL)
        }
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
