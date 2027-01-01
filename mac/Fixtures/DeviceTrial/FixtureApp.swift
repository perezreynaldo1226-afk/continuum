import UIKit
import CryptoKit
import Security

// A narrow disposable test app, not part of Continuum and never shipped in
// its IPA. No network, account, pairing keys, app groups or private data.
@main
final class TrialApplication: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = TrialViewController()
        window.makeKeyAndVisible()
        self.window = window
        return true
    }
}

private struct TrialReport: Codable {
    let schema: Int
    let challenge: String
    let identifier: String
    let version: String
    let build: String
    let executableSHA256: String
    let profileSHA256: String
    let sentinelSHA256: String
}

private enum TrialError: Error { case invalidChallenge, missingBundle, invalidFile, randomFailed }
private enum Trial {
    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    static func read(_ file: URL, maximum: Int) throws -> Data {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size >= 0, size <= maximum else { throw TrialError.invalidFile }
        let data = try Data(contentsOf: file)
        guard data.count == size else { throw TrialError.invalidFile }
        return data
    }
    // Never reset an existing sentinel, even if it is malformed. The
    // previous digest is retained by the Mac for the later refresh comparison.
    static func sentinel() throws -> Data {
        let fm = FileManager.default
        let folder = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let file = folder.appendingPathComponent("continuum-trial-sentinel")
        if fm.fileExists(atPath: file.path) {
            let previous = try read(file, maximum: 32)
            guard previous.count == 32 else { throw TrialError.invalidFile }
            return previous
        }
        var random = Data(count: 32)
        let count = random.count
        let status = random.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        guard status == errSecSuccess else { throw TrialError.randomFailed }
        try random.write(to: file, options: .withoutOverwriting)
        return random
    }
    static func writeReport(challenge: String) throws {
        guard challenge.utf8.count == 64, challenge.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw TrialError.invalidChallenge }
        let bundle = Bundle.main
        guard let identifier = bundle.bundleIdentifier, let executable = bundle.executableURL,
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let profile = bundle.url(forResource: "embedded", withExtension: "mobileprovision") else { throw TrialError.missingBundle }
        // Read the installed files, not a string embedded from the expected plan.
        let code = try read(executable, maximum: 32 * 1024 * 1024)
        let profileBytes = try read(profile, maximum: 4 * 1024 * 1024)
        let persistent = try sentinel()
        let report = TrialReport(schema: 1, challenge: challenge, identifier: identifier, version: version, build: build,
                                 executableSHA256: hash(code), profileSHA256: hash(profileBytes), sentinelSHA256: hash(persistent))
        let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        // The code is our own disposable fixture, no user data. The profile
        // itself is deliberately not exported (it can contain device IDs).
        try code.write(to: documents.appendingPathComponent("trial-executable.bin"), options: .atomic)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(report).write(to: documents.appendingPathComponent("trial-report.json"), options: .atomic)
    }
}

private final class TrialViewController: UIViewController {
    private let challenge = UITextField()
    private let result = UILabel()
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let heading = UILabel()
        heading.text = "Continuum device trial"
        heading.font = .preferredFont(forTextStyle: .title2)
        heading.numberOfLines = 0
        let instructions = UILabel()
        instructions.text = "Paste the one-time challenge from the Mac. This disposable app writes its installed code and a test-data fingerprint to Files."
        instructions.numberOfLines = 0
        challenge.placeholder = "64-character challenge"
        challenge.borderStyle = .roundedRect
        challenge.autocapitalizationType = .none
        challenge.autocorrectionType = .no
        challenge.spellCheckingType = .no
        challenge.accessibilityLabel = "One-time Mac challenge"
        let action = UIButton(type: .system)
        action.setTitle("Write trial report", for: .normal)
        action.addTarget(self, action: #selector(write), for: .touchUpInside)
        result.numberOfLines = 0
        result.accessibilityTraits.insert(.updatesFrequently)
        let stack = UIStackView(arrangedSubviews: [heading, instructions, challenge, action, result])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24)
        ])
    }
    @objc private func write() {
        challenge.resignFirstResponder()
        do {
            try Trial.writeReport(challenge: challenge.text ?? "")
            result.text = "Report written. Export trial-report.json and trial-executable.bin from this app's Files folder to the Mac."
        } catch {
            result.text = "No new report confirmed. Check the challenge and the installed fixture profile."
        }
        UIAccessibility.post(notification: .announcement, argument: result.text)
    }
}
