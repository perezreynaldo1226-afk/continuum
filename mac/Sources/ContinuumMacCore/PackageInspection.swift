import CryptoKit
import Foundation

// Metadata inspection of an app package (.ipa), from the file alone: no device, account or signing. What its parts say
// about themselves, the SHA-256 of the bytes read, and every entry's CRC-32 checked in memory. Nothing is extracted:
// this is not the validation of an extracted copy, which signing will need on a private staged snapshot. The file is
// only read; its size and date are compared afterwards. Signatures, profiles and entitlements are their own step.
public struct BundleEvidence: Equatable, Sendable {
    public enum Kind: String, Sendable { case app, appExtension }
    public let kind: Kind
    public let path: String               // Inside the app: "" for the app itself, "PlugIns/X.appex" for an extension.
    public let identifier: String
    public let version: String?
    public let build: String?
    public let executable: String
    public let minimumOS: String?
}

public struct PackageEvidence: Equatable, Sendable {
    public let size: Int
    public let sha256: String
    public let appName: String            // The .app folder's name.
    public let displayName: String?
    public let app: BundleEvidence
    public let extensions: [BundleEvidence]
    public let frameworks: Int
    public let notes: [String]            // Worth knowing, not reasons to refuse.
    // What each part's program claims about its signature, by part path ("" for the app). Claims, not verification.
    public let claims: [String: Result<SignatureClaims, SignatureProblem>]
}

public enum PackageProblem: Error, Equatable, Sendable {
    case unreadable
    case tooLarge
    case archive(ZipProblem)
    case noApp
    case severalApps
    case info(String)                     // A part's Info.plist is missing, unreadable or incomplete.
    case executableMissing(String)
    case identifier(String)               // An extension not named under the app, or two parts with one name.
    case changedWhileRead
}

public enum PackageInspection {
    public static let largest = 2 << 30

    public static func inspect(_ url: URL, limits: ZipLimits = ZipLimits()) throws -> PackageEvidence {
        let before = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = before?[.size] as? Int else { throw PackageProblem.unreadable }
        guard size <= largest else { throw PackageProblem.tooLarge }
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped), data.count == size else { throw PackageProblem.unreadable }
        let evidence = try inspect(data: data, limits: limits)
        let after = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard after?[.size] as? Int == size, after?[.modificationDate] as? Date == before?[.modificationDate] as? Date else {
            throw PackageProblem.changedWhileRead
        }
        return evidence
    }

    public static func inspect(data: Data, limits: ZipLimits = ZipLimits()) throws -> PackageEvidence {
        let zip: ZipArchive
        do { zip = try ZipArchive(data: data, limits: limits) } catch let p as ZipProblem { throw PackageProblem.archive(p) }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        do { try zip.verifyAll() } catch let p as ZipProblem { throw PackageProblem.archive(p) }

        var notes: [String] = []
        let apps = Set(zip.entries.compactMap { e -> String? in
            let parts = e.name.split(separator: "/")
            return parts.count >= 2 && parts[0] == "Payload" && parts[1].hasSuffix(".app") ? String(parts[1]) : nil
        })
        guard !apps.isEmpty else { throw PackageProblem.noApp }
        guard apps.count == 1, let appName = apps.first else { throw PackageProblem.severalApps }
        let root = "Payload/\(appName)/"
        let outside = Set(zip.entries.compactMap { e -> String? in
            e.name.hasPrefix(root) || e.name == "Payload/" || e.name == root ? nil : String(e.name.split(separator: "/").first ?? "")
        })
        if !outside.isEmpty { notes.append("Also in the package, outside the app: " + outside.sorted().joined(separator: ", ")) }

        let (app, info) = try part(zip, root: root, path: "", kind: .app)
        func claimed(_ b: BundleEvidence) throws -> Result<SignatureClaims, SignatureProblem> {
            let dir = root + (b.path.isEmpty ? "" : b.path + "/")
            let bytes: Data
            do { bytes = try zip.read(zip.entry(dir + b.executable)!) } catch let p as ZipProblem { throw PackageProblem.archive(p) }
            return Result { try CodeSignatureReader.claims(bytes) }.mapError { $0 as! SignatureProblem }
        }
        var seen: Set<String> = [app.identifier]
        var extensions: [BundleEvidence] = []
        let extensionDirs = Set(zip.entries.compactMap { e -> String? in
            let inside = e.name.dropFirst(root.count).split(separator: "/")
            guard e.name.hasPrefix(root), inside.count >= 2, inside[0] == "PlugIns" || inside[0] == "Extensions",
                  inside[1].hasSuffix(".appex") else { return nil }
            return "\(inside[0])/\(inside[1])"
        })
        for dir in extensionDirs.sorted() {
            let (x, _) = try part(zip, root: root, path: dir, kind: .appExtension)
            guard x.identifier.hasPrefix(app.identifier + ".") else { throw PackageProblem.identifier(dir) }
            guard seen.insert(x.identifier).inserted else { throw PackageProblem.identifier(dir) }
            extensions.append(x)
        }
        let frameworks = Set(zip.entries.compactMap { e -> String? in
            let inside = e.name.dropFirst(root.count).split(separator: "/")
            return e.name.hasPrefix(root) && inside.count >= 2 && inside[0] == "Frameworks" ? String(inside[1]) : nil
        }).count
        if zip.entries.contains(where: { $0.name.hasPrefix(root + "Watch/") }) { notes.append("It contains a Watch app.") }
        if app.minimumOS == nil { notes.append("The app doesn't say which iOS it needs.") }
        var claims: [String: Result<SignatureClaims, SignatureProblem>] = [:]
        for b in [app] + extensions { claims[b.path] = try claimed(b) }
        return PackageEvidence(size: data.count, sha256: digest, appName: appName,
                               displayName: (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String),
                               app: app, extensions: extensions, frameworks: frameworks, notes: notes, claims: claims)
    }

    static func part(_ zip: ZipArchive, root: String, path: String, kind: BundleEvidence.Kind) throws -> (BundleEvidence, [String: Any]) {
        let dir = root + (path.isEmpty ? "" : path + "/")
        let label = path.isEmpty ? "the app" : path
        guard let entry = zip.entry(dir + "Info.plist"), !entry.isDirectory else { throw PackageProblem.info(label) }
        let bytes: Data
        do { bytes = try zip.read(entry) } catch let p as ZipProblem { throw PackageProblem.archive(p) }
        guard let info = (try? PropertyListSerialization.propertyList(from: bytes, format: nil)) as? [String: Any],
              let identifier = info["CFBundleIdentifier"] as? String, !identifier.isEmpty,
              let executable = info["CFBundleExecutable"] as? String, !executable.isEmpty else { throw PackageProblem.info(label) }
        guard !executable.contains("/"), executable != ".", executable != "..",
              let program = zip.entry(dir + executable), !program.isDirectory, program.size > 0 else {
            throw PackageProblem.executableMissing(label)
        }
        return (BundleEvidence(kind: kind, path: path, identifier: identifier,
                               version: info["CFBundleShortVersionString"] as? String, build: info["CFBundleVersion"] as? String,
                               executable: executable, minimumOS: info["MinimumOSVersion"] as? String), info)
    }
}
