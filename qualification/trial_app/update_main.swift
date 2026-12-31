// The test app of UPDATE_TRIAL.md, in two versions built from this file (A, and B with -D CONTINUUM_UPDATE_B). It keeps one
// check value, a random number that is no secret, in two places: a file in its Documents and an item in its own keychain.
// Version A writes it on its first start; version B, installed over A, only reads it. Each shows what it found as a short
// code, so that the owner can tell Setup. No network, no extensions, no shared storage, no other app's data.
import Security
import UIKit

#if CONTINUUM_UPDATE_B
let version = "B"
#else
let version = "A"
#endif
let service = "continuum.qualification.update"
let fileName = "continuum-check.json"

func documentsFile() -> URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(fileName)
}

/// The value in Documents: {"value": hex, "written_by": "A", "seen_by": [...]}.
func readFile() -> [String: Any]? {
    guard let data = try? Data(contentsOf: documentsFile()) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

func writeFile(_ object: [String: Any]) -> Bool {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return false }
    return (try? data.write(to: documentsFile(), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
}

func readKeychain() -> String? {
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: "check", kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
    var found: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
    return String(data: data, encoding: .utf8)
}

func writeKeychain(_ value: String) -> Bool {
    let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                               kSecAttrAccount as String: "check", kSecValueData as String: Data(value.utf8),
                               kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
    return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
}

func code(_ value: String?) -> String {
    guard let value, value.count >= 6 else { return "none" }
    return String(value.prefix(6)).uppercased()
}

/// What this start found, in a few words the owner can type.
func lines() -> [String] {
    var file = readFile()
    var key = readKeychain()
    var wrote = false
    if version == "A" && file == nil && key == nil {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return ["Version A", "No random number"] }
        let value = bytes.map { String(format: "%02x", $0) }.joined()
        wrote = writeFile(["value": value, "written_by": "A", "seen_by": ["A"]]) && writeKeychain(value)
        file = readFile()
        key = readKeychain()
    } else if var seen = file?["seen_by"] as? [String], !seen.contains(version), let f = file {
        seen.append(version)                                        // Only a note that this version saw it; the value stays.
        var updated = f
        updated["seen_by"] = seen
        _ = writeFile(updated)
    }
    let fileValue = file?["value"] as? String
    return ["Continuum update test, version \(version)",
            wrote ? "Wrote the check value now" : "Wrote nothing now",
            "Documents: \(code(fileValue))",
            "Keychain: \(code(key))",
            fileValue != nil && fileValue == key ? "Both the same" : "Not the same"]
}

// iOS 27 refuses to start an app without the scene lifecycle (UIApplicationEvaluateRuntimeIssueForNoSceneLifecycleAdoption,
// the first trial app's crash): the window belongs to a scene, which Info.plist's UIApplicationSceneManifest names.
final class Delegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Default", sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let label = UILabel()
        label.text = lines().joined(separator: "\n")
        label.font = .monospacedSystemFont(ofSize: 20, weight: .regular)
        label.numberOfLines = 0
        label.textAlignment = .center
        let screen = UIViewController()
        screen.view.backgroundColor = .systemBackground
        screen.view.addSubview(label)
        label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: screen.view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: screen.view.centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: screen.view.widthAnchor, constant: -40),
        ])
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = screen
        window.makeKeyAndVisible()
        self.window = window
    }
}

UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(Delegate.self))
