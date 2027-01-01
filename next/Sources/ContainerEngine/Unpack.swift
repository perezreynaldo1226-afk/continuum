// Unpacks a package's app into a new folder, refusing anything that could write outside it: absolute or ".." paths,
// links, names that collide when case is ignored (as on iOS), and a package that changed since it was inspected.

import ContinuumCore
import Foundation

extension ContainerEngine {
    /// Unpacks the app of `package` into `folder` (which must not exist yet) and returns the app folder.
    /// `report` must come from `inspect` of the same bytes: the digest is checked again first.
    public func unpack(_ package: URL, report: PackageReport, into folder: URL) throws -> URL {
        func refuse(_ why: String) -> EngineError { EngineError(.container, .invalidPackage, why) }
        guard try Self.digest(package) == report.digest else { throw refuse("The package changed since it was inspected.") }
        let archive = try PackageArchive(url: package)
        let root = "Payload/\(report.appFolder)/"
        var seen = Set<String>()
        var files: [(PackageArchive.Entry, [Substring])] = []
        for entry in archive.entries.values where entry.name != "Payload/" {
            guard entry.name.hasPrefix(root) else { throw refuse("\(entry.name) is outside the app.") }
            let parts = entry.name.dropFirst("Payload/".count).split(separator: "/", omittingEmptySubsequences: false)
            let meaningful = entry.isFolder ? parts.dropLast() : parts[...]
            guard meaningful.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw refuse("\(entry.name) has an unsafe path.") }
            guard !entry.isLink else { throw refuse("\(entry.name) is a link; links aren't unpacked.") }
            guard seen.insert(meaningful.joined(separator: "/").lowercased()).inserted else {
                throw refuse("\(entry.name) collides with another file when case is ignored.")
            }
            files.append((entry, Array(meaningful)))
        }
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let payload = folder.appendingPathComponent("Payload", isDirectory: true)
        // Folders first, shortest first, so every file's parent exists.
        for (entry, parts) in files.sorted(by: { $0.1.count < $1.1.count }) {
            let url = parts.reduce(payload) { $0.appendingPathComponent(String($1)) }
            if entry.isFolder {
                try manager.createDirectory(at: url, withIntermediateDirectories: true)
            } else {
                try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard manager.createFile(atPath: url.path, contents: try archive.data(entry.name),
                                         attributes: [.posixPermissions: entry.isExecutable ? 0o755 : 0o644]) else {
                    throw EngineError(.container, .internalFailure, "\(entry.name) couldn't be written.")
                }
            }
        }
        let app = payload.appendingPathComponent(report.appFolder, isDirectory: true)
        // Nothing resolved outside the folder.
        let base = app.resolvingSymlinksInPath().path + "/"
        let walker = manager.enumerator(at: app, includingPropertiesForKeys: [.isSymbolicLinkKey])
        while let item = walker?.nextObject() as? URL {
            guard (try item.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true,
                  item.resolvingSymlinksInPath().path.hasPrefix(base) else {
                throw EngineError(.container, .internalFailure, "An unpacked file ended up outside the app.")
            }
        }
        return app
    }
}
