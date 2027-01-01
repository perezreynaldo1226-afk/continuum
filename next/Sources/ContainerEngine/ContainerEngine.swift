// The Container engine: import and inspection first. It reads a package without unpacking or changing it, and says
// which ways it can run. Preparing, running and stopping hosted apps come next, behind the same interface.

import CryptoKit
import ContinuumCore
import Foundation

public struct ContainerEngine: ContainerEngineAPI {
    public static let capabilities = [
        EngineCapability(.container, "inspect", .macOnly, "Reads packages on the Mac in tests; the same code builds for iOS."),
        EngineCapability(.container, "run hosted", .unavailable, "Not built yet."),
    ]

    public init() {}

    public func inspect(_ package: URL) throws -> PackageReport {
        let digest = try Self.digest(package)
        let archive = try PackageArchive(url: package)
        // Exactly one app, directly in Payload.
        let apps = Set(archive.entries.keys.compactMap { name -> String? in
            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
            return parts.count >= 3 && parts[0] == "Payload" && parts[1].hasSuffix(".app") ? String(parts[1]) : nil
        })
        guard apps.count == 1, let appFolder = apps.first else {
            throw EngineError(.container, .invalidPackage, "The package must hold exactly one app in its Payload folder; it has \(apps.count).")
        }
        let root = "Payload/\(appFolder)/"
        for name in archive.entries.keys where !name.hasPrefix("Payload/") || name.contains("/../") || name.hasPrefix("/") {
            throw EngineError(.container, .invalidPackage, "The package has a file outside its app: \(name)")
        }

        var parts: [PackageReport.Part] = []
        var notes: [String] = []
        let app = try part(.app, path: "", root: root, archive: archive)
        parts.append(app)
        // Extensions and frameworks directly inside the app (nested ones are read with their parent's signature).
        let inside = Set(archive.entries.keys.compactMap { name -> String? in
            guard name.hasPrefix(root) else { return nil }
            let rest = name.dropFirst(root.count).split(separator: "/", omittingEmptySubsequences: false)
            guard rest.count >= 3, rest[0] == "PlugIns" || rest[0] == "Extensions" || rest[0] == "Frameworks" else { return nil }
            let folder = rest[1]
            guard folder.hasSuffix(".appex") || folder.hasSuffix(".framework") else { return nil }
            return "\(rest[0])/\(folder)"
        })
        for path in inside.sorted() {
            let kind: PackageReport.Part.Kind = path.hasSuffix(".appex") ? .appExtension : .framework
            do {
                parts.append(try part(kind, path: path, root: root, archive: archive))
            } catch let error as EngineError where kind == .framework {
                notes.append("\(path) couldn't be read: \(error.message)")
            }
        }
        for extensionPart in parts where extensionPart.kind == .appExtension && !extensionPart.identifier.hasPrefix(app.identifier + ".") {
            notes.append("\(extensionPart.path) is named \(extensionPart.identifier), outside the app's \(app.identifier).")
        }
        if parts.contains(where: \.encrypted) { notes.append("Parts are encrypted for the App Store; they can't run here.") }
        let info = try plist(root + "Info.plist", archive)
        let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? appFolder.replacingOccurrences(of: ".app", with: "")
        return PackageReport(digest: digest, appFolder: appFolder, name: name, parts: parts, notes: notes)
    }

    public func assess(_ report: PackageReport) -> [ExecutionMode: Result<Void, EngineError>] {
        let app = report.app
        func no(_ why: String) -> Result<Void, EngineError> { .failure(EngineError(.container, .unsupported, why)) }
        var native: Result<Void, EngineError> = .success(())
        var hosted: Result<Void, EngineError> = .success(())
        if report.parts.contains(where: \.encrypted) {
            native = no("It is encrypted for the App Store.")
            hosted = native
        } else if !app.architectures.contains(where: { $0.hasPrefix("arm64") }) {
            native = no("It has no arm64 program.")
            hosted = native
        } else {
            let hostedLimits = report.parts.filter { $0.kind == .appExtension }.map(\.path)
            if !hostedLimits.isEmpty {
                hosted = no("Its extensions (\(hostedLimits.joined(separator: ", "))) only work when it is installed as its own app.")
            }
        }
        return [.native: native, .hosted: hosted]
    }

    // MARK: Reading parts

    private func part(_ kind: PackageReport.Part.Kind, path: String, root: String, archive: PackageArchive) throws -> PackageReport.Part {
        let folder = root + (path.isEmpty ? "" : path + "/")
        let info = try plist(folder + "Info.plist", archive)
        guard let identifier = info["CFBundleIdentifier"] as? String, !identifier.isEmpty else {
            throw EngineError(.container, .invalidPackage, "\(path.isEmpty ? "The app" : path) has no identifier.")
        }
        let executable = info["CFBundleExecutable"] as? String
        var summary = MachOSummary()
        if let executable {
            guard !executable.contains("/"), executable != "..", let data = try? archive.data(folder + executable) else {
                throw EngineError(.container, .invalidPackage, "\(path.isEmpty ? "The app" : path)'s program \(executable) is missing.")
            }
            do { summary = try MachOSummary.read(data) } catch {
                throw EngineError(.container, .invalidPackage, "\(path.isEmpty ? "The app" : path)'s program isn't a valid program file.")
            }
        } else if kind != .framework {
            throw EngineError(.container, .invalidPackage, "\(path.isEmpty ? "The app" : path) names no program.")
        }
        return .init(kind: kind, path: path, identifier: identifier, executable: executable,
                     version: info["CFBundleShortVersionString"] as? String, minimumOS: info["MinimumOSVersion"] as? String,
                     architectures: summary.architectures, encrypted: summary.encrypted, signed: summary.signed,
                     entitlementKeys: (summary.entitlements?.keys).map { $0.sorted() } ?? [])
    }

    private func plist(_ name: String, _ archive: PackageArchive) throws -> [String: Any] {
        guard let data = try? archive.data(name),
              let value = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw EngineError(.container, .invalidPackage, "\(name) is missing or unreadable.")
        }
        return value
    }

    static func digest(_ url: URL) throws -> PackageDigest {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw EngineError(.container, .invalidPackage, "The package can't be opened.")
        }
        defer { try? handle.close() }
        var hash = SHA256(), size = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hash.update(data: chunk)
            size += chunk.count
        }
        return PackageDigest(size: size, sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

extension ContainerEngine {
    /// The size and SHA-256 of a file.
    public static func digestOf(_ url: URL) throws -> PackageDigest { try digest(url) }

    /// The entitlements a program's code signature claims, or nil when it has none.
    public static func signedEntitlements(of program: URL) throws -> [String: Any]? {
        try MachOSummary.read(Data(contentsOf: program)).entitlements
    }
}
