// Hosted apps: each app Continuum runs inside itself has its own folder under Continuum's storage, with the app
// in App/ and its data in Data/, apart from Continuum's data and every other app's. A launch is a one-time request
// that Continuum takes when it starts, before any of its own screens; ContainerRuntime then runs the app.
//
// A program built to be loaded (a library) runs as it is. An ordinary app program is converted (ProgramConverter) and
// the whole app is then signed again with the owner's key, because its bytes changed; without a key it is refused.

import ContinuumCore
import ContinuumPackage
import CryptoKit
import Foundation

public struct HostedApp: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public let bundleIdentifier: String
    /// The app folder's name (like Sentinel.app) and its program's name.
    public let appFolder: String
    public let executable: String
    public let source: PackageDigest
    public let preparedAt: Date
    /// SHA-256 of the program as prepared (after any conversion and signing), checked again before it is loaded.
    /// Apps prepared before this was recorded have none and must be prepared again.
    public let programSHA256: String?

    /// Where its data is, for the shared Installation record.
    public var dataLocation: Installation.DataLocation { .hosted(folder: "Hosted/\(id.uuidString)/Data") }
}

public struct HostedStore: Sendable {
    public let root: URL
    let keychain: any HostedKeychainAccess
    public init(root: URL, keychain: any HostedKeychainAccess = SystemHostedKeychain()) { self.root = root; self.keychain = keychain }

    static func refuse(_ why: String) -> EngineError { EngineError(.container, .invalidPackage, why) }

    var hosted: URL { root.appendingPathComponent("Hosted", isDirectory: true) }
    func folder(_ id: UUID) -> URL { hosted.appendingPathComponent(id.uuidString, isDirectory: true) }
    public func bundle(_ app: HostedApp) -> URL {
        folder(app.id).appendingPathComponent("App/Payload", isDirectory: true).appendingPathComponent(app.appFolder, isDirectory: true)
    }
    public func data(_ app: HostedApp) -> URL { folder(app.id).appendingPathComponent("Data", isDirectory: true) }
    var request: URL { hosted.appendingPathComponent("launch.json") }

    /// Unpacks `package` (inspected as `report`) as hosted app `id`, with an empty data folder of its own. `key`: the
    /// owner's signing key, needed only when the app's program has to be converted.
    public func prepare(_ package: URL, report: PackageReport, id: UUID, key: BundleSigner.Key? = nil, now: Date = Date()) throws -> HostedApp {
        let manager = FileManager.default
        if case .failure(let why)? = ContainerEngine().assess(report)[.hosted] { throw why }
        try manager.createDirectory(at: hosted, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let folder = folder(id)
        guard !manager.fileExists(atPath: folder.path) else { throw Self.refuse("That app is already prepared.") }
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let unpacked = try ContainerEngine().unpack(package, report: report, into: folder.appendingPathComponent("App"))
            let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: unpacked.appendingPathComponent("Info.plist")),
                                                                  format: nil) as? [String: Any]
            guard let executable = info?["CFBundleExecutable"] as? String, Self.isProgramName(executable) else {
                throw Self.refuse("The app doesn't name its program.")
            }
            try Self.requireRegularFile(unpacked.appendingPathComponent(executable))
            if key != nil, (try? Self.checkLoadableProgram(unpacked.appendingPathComponent(executable))) == nil {
                try Self.convertForHosting(app: unpacked, executable: executable, key: key!, now: now)
            }
            try Self.checkLoadableProgram(unpacked.appendingPathComponent(executable))
            let data = folder.appendingPathComponent("Data")
            for path in ["Documents", "Library/Preferences", "Library/Caches", "tmp"] {
                try manager.createDirectory(at: data.appendingPathComponent(path), withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
            }
            try JSONEncoder().encode(ContainerEngine.hostedLimits(report)).write(to: folder.appendingPathComponent("limits.json"), options: .atomic)
            try assignKeychain(to: folder)
            let app = HostedApp(id: id, name: report.name, bundleIdentifier: report.app.identifier, appFolder: unpacked.lastPathComponent,
                                executable: executable, source: report.digest, preparedAt: now,
                                programSHA256: try Self.programDigest(unpacked.appendingPathComponent(executable)))
            try JSONEncoder().encode(app).write(to: folder.appendingPathComponent("app.json"), options: .atomic)
            return app
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }

    /// Converts the app's program to a loadable one and signs the whole app again with `key` (no entitlements: a
    /// hosted app's code runs with Continuum's).
    public static func convertForHosting(app: URL, executable: String, key: BundleSigner.Key, now: Date = Date()) throws {
        let url = app.appendingPathComponent(executable)
        do {
            let converted = try ProgramConverter.convert(Data(contentsOf: url))
            try converted.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        } catch let problem as ProgramConverter.Problem {
            throw refuse("Its program can't be converted: \(problem.reason).")
        }
        // The old seal no longer matches; the new signature writes its own.
        try? FileManager.default.removeItem(at: app.appendingPathComponent("_CodeSignature"))
        do { _ = try BundleSigner.sign(bundle: app, entitlements: [:], key: key, now: now) } catch let problem as BundleSigner.Problem {
            throw refuse("It couldn't be signed: \(problem.reason).")
        }
    }

    /// A program Continuum can load: a thin arm64 library. An ordinary app program is refused with the reason.
    /// A program name is one plain file name: not empty, not "." or "..", no "/" and no NUL, at most 255 bytes.
    public static func isProgramName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\u{0}") && name.utf8.count <= 255
    }

    /// The program must be a regular file itself, not a folder or a link.
    public static func requireRegularFile(_ program: URL) throws {
        let type = (try? FileManager.default.attributesOfItem(atPath: program.path))?[.type] as? FileAttributeType
        guard type == .typeRegular else { throw refuse("Its program isn't a plain file.") }
    }

    /// SHA-256 of the program, read in pieces (a program can be large).
    public static func programDigest(_ program: URL) throws -> String {
        try requireRegularFile(program)
        let handle = try FileHandle(forReadingFrom: program)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The program's Mach-O header and load commands only (what finding its starting point needs), at most 1 MiB.
    public static func programHeader(_ program: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: program)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 32) ?? Data()
        guard header.count == 32 else { throw refuse("Its program is too short.") }
        let commands = Int(header.u32(20))
        guard commands <= (1 << 20) - 32 else { throw refuse("Its program's load commands are too large.") }
        let rest = try handle.read(upToCount: commands) ?? Data()
        guard rest.count == commands else { throw refuse("Its program ends inside its load commands.") }
        return header + rest
    }

    public static func checkLoadableProgram(_ program: URL) throws {
        let handle = try FileHandle(forReadingFrom: program)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 16) ?? Data()
        guard header.count == 16, header.u32(0) == 0xFEED_FACF, header.u32(4) == 0x0100_000C else {
            throw refuse("Its program isn't a single arm64 program.")
        }
        switch header.u32(12) {
        case 6: return
        case 2: throw refuse("Its program is an ordinary app program. Running it inside Continuum needs it converted and signed with your certificate first.")
        default: throw refuse("Its program is neither an app nor a library.")
        }
    }

    /// What won't work for the app inside Continuum, as found when it was prepared (ContainerEngine.hostedLimits).
    public func limits(_ app: HostedApp) -> [String] {
        (try? JSONDecoder().decode([String].self, from: Data(contentsOf: folder(app.id).appendingPathComponent("limits.json")))) ?? []
    }

    /// The app's keychain slot, or nil for an app prepared before hosted apps had their own keychains.
    public func keychainSlot(_ app: HostedApp) -> Int? { keychainSlot(in: folder(app.id)) }

    func keychainSlot(in folder: URL) -> Int? {
        (try? JSONDecoder().decode(Int.self, from: Data(contentsOf: folder.appendingPathComponent("keychain.json"))))
            .flatMap { (1...HostedKeychain.slots).contains($0) ? $0 : nil }
    }

    /// Gives the folder the lowest keychain slot no other folder has (kept data keeps its slot), wiped first.
    func assignKeychain(to folder: URL) throws {
        let folders = (try? FileManager.default.contentsOfDirectory(at: hosted, includingPropertiesForKeys: nil)) ?? []
        let taken = Set(folders.filter { $0.standardizedFileURL != folder.standardizedFileURL }.compactMap(keychainSlot(in:)))
        guard let slot = (1...HostedKeychain.slots).first(where: { !taken.contains($0) }) else {
            throw Self.refuse("Continuum can host \(HostedKeychain.slots) apps at most. Remove one first.")
        }
        guard keychain.wipe(slot: slot) else {
            throw Self.refuse("This Continuum isn't signed with room for hosted apps' keychains.")
        }
        try JSONEncoder().encode(slot).write(to: folder.appendingPathComponent("keychain.json"), options: .atomic)
    }

    public func apps() -> [HostedApp] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: hosted, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { try? JSONDecoder().decode(HostedApp.self, from: Data(contentsOf: $0.appendingPathComponent("app.json"))) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Removes the app and, unless `keepingData`, its data.
    /// A file shared to Continuum for this app: copied into its Documents/Inbox (where iOS puts files an app is
    /// given), under its own name, or "name 2.ext" and so on if that's taken. Returns where it went.
    @discardableResult
    public func receive(_ file: URL, for app: HostedApp) throws -> URL {
        let manager = FileManager.default
        let inbox = data(app).appendingPathComponent("Documents/Inbox", isDirectory: true)
        try manager.createDirectory(at: inbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let base = file.deletingPathExtension().lastPathComponent, ext = file.pathExtension
        var target = inbox.appendingPathComponent(file.lastPathComponent)
        var n = 2
        while manager.fileExists(atPath: target.path) {
            target = inbox.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"); n += 1
        }
        try manager.copyItem(at: file, to: target)
        return target
    }

    /// Called whenever an app is removed, with its id: for what the system keeps about it outside its folder, such
    /// as its scheduled reminders. Set once by the app.
    nonisolated(unsafe) public static var onRemove: ((UUID) -> Void)?

    public func remove(_ app: HostedApp, keepingData: Bool = false) throws {
        defer { Self.onRemove?(app.id) }
        let manager = FileManager.default
        if keepingData {
            try manager.removeItem(at: folder(app.id).appendingPathComponent("App"))
            try manager.removeItem(at: folder(app.id).appendingPathComponent("app.json"))
        } else {
            // Its keychain goes with its data.
            if let slot = keychainSlot(app) { _ = keychain.wipe(slot: slot) }
            removeSettings(app.id)
            try manager.removeItem(at: folder(app.id))
        }
        if let pending = try? JSONDecoder().decode(UUID.self, from: Data(contentsOf: request)), pending == app.id {
            try? manager.removeItem(at: request)
        }
    }

    /// The name of a hosted app's own settings; its app group settings are "<name>.<group>".
    public static func settingsDomain(_ id: UUID) -> String { "org.continuum.next.hosted.\(id.uuidString.lowercased())" }

    static var preferences: URL { FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Preferences") }

    /// The app's settings domains that exist: its own, and "<domain>.<group>" for each app group it used.
    public func settingsDomains(_ id: UUID) -> [String] {
        let domain = Self.settingsDomain(id)
        return ((try? FileManager.default.contentsOfDirectory(atPath: Self.preferences.path)) ?? [])
            .filter { $0.hasSuffix(".plist") }.map { String($0.dropLast(6)) }
            .filter { $0 == domain || $0.hasPrefix(domain + ".") }.sorted()
    }

    /// Removes the app's settings (its own and its groups'), which the system keeps in Continuum's Preferences.
    public func removeSettings(_ id: UUID) {
        let preferences = Self.preferences
        for name in settingsDomains(id) {
            UserDefaults.standard.removePersistentDomain(forName: name)
            // Let the settings service finish writing before the (now empty) file goes.
            CFPreferencesAppSynchronize(name as CFString)
            try? FileManager.default.removeItem(at: preferences.appendingPathComponent(name + ".plist"))
        }
    }

    /// Asks for `app` to run the next time Continuum starts.
    public func requestLaunch(_ app: HostedApp) throws {
        guard apps().contains(app) else { throw Self.refuse("That app isn't prepared.") }
        try JSONEncoder().encode(app.id).write(to: request, options: .atomic)
    }

    /// The app asked for, if any. The request is used up: a failed start doesn't repeat at the next launch.
    /// Taking it counts as opening the app (see `lastOpened`).
    public func takeLaunch(now: Date = Date()) -> HostedApp? {
        guard let data = try? Data(contentsOf: request) else { return nil }
        try? FileManager.default.removeItem(at: request)
        guard let id = try? JSONDecoder().decode(UUID.self, from: data), let app = apps().first(where: { $0.id == id }) else { return nil }
        try? JSONEncoder().encode(now).write(to: folder(app.id).appendingPathComponent("opened.json"), options: .atomic)
        return app
    }

    /// When `app` was last started, if ever.
    public func lastOpened(_ app: HostedApp) -> Date? {
        try? JSONDecoder().decode(Date.self, from: Data(contentsOf: folder(app.id).appendingPathComponent("opened.json")))
    }
}

private extension Data {
    func u32(_ at: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(self[startIndex + at + $1]) << (8 * UInt32($1)) }
    }
}
