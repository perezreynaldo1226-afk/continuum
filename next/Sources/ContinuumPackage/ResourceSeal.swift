// The bundle seal (_CodeSignature/CodeResources): a hash of every resource file, under the standard iOS rules
// Apple's codesign writes for an app. The main executable and the bundle's own _CodeSignature aren't sealed. On iOS a
// nested framework or extension, signed first, is sealed file by file like everything else (its program and its
// own CodeResources included), not by CodeDirectory hash as on the Mac; codesign's verification requires that form.
// Checked byte for byte against seals Apple wrote.

import CryptoKit
import Foundation

public enum ResourceSeal {
    public struct Problem: Error, Equatable, Sendable { public let reason: String }

    /// The seal of the bundle at `bundle` with main executable `executable`. Symbolic links are refused: an iPhone
    /// app has no reason to carry them.
    public static func build(bundle: URL, executable: String) throws -> Data {
        let manager = FileManager.default
        var files: [String: Any] = [:], files2: [String: Any] = [:]
        let base = bundle.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        guard let walker = manager.enumerator(at: bundle, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]) else {
            throw Problem(reason: "the bundle can't be read")
        }
        while let item = walker.nextObject() as? URL {
            let path = String(item.standardizedFileURL.resolvingSymlinksInPath().path.dropFirst(base.count))
            let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
            if values.isSymbolicLink == true { throw Problem(reason: "\(path) is a symbolic link") }
            if path == "_CodeSignature" || path == executable { if values.isDirectory == true { walker.skipDescendants() }; continue }
            guard values.isRegularFile == true else { continue }
            let data = try Data(contentsOf: item)
            let optional = path.range(of: #"^.*\.lproj/"#, options: .regularExpression) != nil
            let omitted = path.range(of: #"^.*\.lproj/locversion.plist$"#, options: .regularExpression) != nil
            if !omitted {
                let sha1 = Data(Insecure.SHA1.hash(data: data))
                files[path] = optional ? ["hash": sha1, "optional": true] as [String: Any] : sha1
            }
            let omitted2 = omitted || path == "Info.plist" || path == "PkgInfo"
                || path.range(of: #"^(.*/)?\.DS_Store$"#, options: .regularExpression) != nil
            if !omitted2 {
                var entry: [String: Any] = ["hash2": Data(SHA256.hash(data: data))]
                if optional { entry["optional"] = true }
                files2[path] = entry
            }
        }
        let root: [String: Any] = ["files": files, "files2": files2, "rules": rules, "rules2": rules2]
        return try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
    }

    /// The standard rules, exactly as codesign writes them for an iOS app.
    static let rules: [String: Any] = [
        "^.*": true,
        #"^.*\.lproj/"#: ["optional": true, "weight": 1000.0],
        #"^.*\.lproj/locversion.plist$"#: ["omit": true, "weight": 1100.0],
        #"^Base\.lproj/"#: ["weight": 1010.0],
        "^version.plist$": true,
    ]
    static let rules2: [String: Any] = [
        #".*\.dSYM($|/)"#: ["weight": 11.0],
        #"^(.*/)?\.DS_Store$"#: ["omit": true, "weight": 2000.0],
        "^.*": true,
        #"^.*\.lproj/"#: ["optional": true, "weight": 1000.0],
        #"^.*\.lproj/locversion.plist$"#: ["omit": true, "weight": 1100.0],
        #"^Base\.lproj/"#: ["weight": 1010.0],
        #"^Info\.plist$"#: ["omit": true, "weight": 20.0],
        "^PkgInfo$": ["omit": true, "weight": 20.0],
        #"^embedded\.provisionprofile$"#: ["weight": 20.0],
        #"^version\.plist$"#: ["weight": 20.0],
    ]
}
