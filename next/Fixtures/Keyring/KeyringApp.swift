// Keyring: a test app for hosted keychains. At launch it saves one secret, then writes what it can see into
// Documents/keyring.json: every generic password it can list, and whether it can read Continuum's own marker,
// even when asking for Continuum's group by name, and at load time, before its own code runs. Hosted in Continuum, it should see only its own secret.
import Security
import SwiftUI

@main
struct KeyringApp: App {
    @State private var summary = Keyring.run()
    var body: some Scene { WindowGroup { Text(summary).padding() } }
}

enum Keyring {
    static func run() -> String {
        let me = Bundle.main.bundleIdentifier ?? "?"
        let added = SecItemAdd([kSecClass: kSecClassGenericPassword, kSecAttrService: "keyring", kSecAttrAccount: "secret",
                                kSecValueData: Data(me.utf8)] as CFDictionary, nil)
        var found: CFTypeRef?
        let listed = SecItemCopyMatching([kSecClass: kSecClassGenericPassword, kSecMatchLimit: kSecMatchLimitAll,
                                          kSecReturnAttributes: true, kSecReturnData: true] as CFDictionary, &found)
        let items = (found as? [[CFString: Any]] ?? []).map { item in
            "\(item[kSecAttrService] as? String ?? "")/\(item[kSecAttrAccount] as? String ?? "")=" +
                String(decoding: item[kSecValueData] as? Data ?? Data(), as: UTF8.self)
        }.sorted()
        let groups = Set((found as? [[CFString: Any]] ?? []).compactMap { $0[kSecAttrAccessGroup] as? String }).sorted()
        // Continuum's marker, asked for with Continuum's own group named explicitly.
        let prefix = groups.first.map { String($0.prefix { $0 != "." }) } ?? "SIMULATOR1"
        var marker: CFTypeRef?
        let direct = SecItemCopyMatching([kSecClass: kSecClassGenericPassword, kSecAttrService: "org.continuum.next.marker",
                                          kSecAttrAccessGroup: "\(prefix).org.continuum.next", kSecReturnData: true] as CFDictionary, &marker)
        let report: [String: Any] = ["me": me, "added": Int(added), "listed": Int(listed), "items": items, "groups": groups,
                                     "continuumMarker": Int(direct),
                                     // What its start-up code (Early.c) got when it asked for Continuum's marker.
                                     "earlyMarker": ProcessInfo.processInfo.environment["KEYRING_EARLY_MARKER"] ?? "not run"]
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: documents.appendingPathComponent("keyring.json"))
        return "\(me): \(items.count) item(s) visible"
    }
}
