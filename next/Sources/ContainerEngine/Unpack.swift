// Unpacks a package's app into a new folder. The archive's own checks (ZipArchive) already refuse unsafe names,
// links, case and Unicode collisions, overlaps and damage; this adds that every entry is inside the one app, keeps
// executable modes, confirms nothing resolved outside the folder, and binds the result to the inspected digest.

import ContinuumCore
import ContinuumPackage
import Foundation

extension ContainerEngine {
    /// Unpacks the app of `package` into `folder` (which must not exist yet) and returns the app folder.
    /// `report` must come from `inspect` of the same bytes: the digest is checked before and after.
    public func unpack(_ package: URL, report: PackageReport, into folder: URL) throws -> URL {
        guard try Self.digest(package) == report.digest else { throw Self.refuse("The package changed since it was inspected.") }
        let zip: ZipArchive
        do { zip = try ZipArchive(source: try FileSource(package)) } catch { throw Self.refuse(Self.explain(error)) }
        let root = "Payload/\(report.appFolder)/"
        for entry in zip.entries where entry.name != "Payload/" && !entry.name.hasPrefix(root) {
            throw Self.refuse("\(entry.name) is outside the app.")
        }
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let payload = folder.appendingPathComponent("Payload", isDirectory: true)
        do {
            for entry in zip.entries.sorted(by: { $0.name.count < $1.name.count }) where entry.name != "Payload/" {
                let url = payload.appendingPathComponent(String(entry.name.dropFirst("Payload/".count)))
                if entry.isDirectory {
                    try manager.createDirectory(at: url, withIntermediateDirectories: true)
                } else {
                    try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let bytes: Data
                    do { bytes = try zip.read(entry) } catch { throw Self.refuse(Self.explain(error)) }
                    guard manager.createFile(atPath: url.path, contents: bytes,
                                             attributes: [.posixPermissions: entry.isExecutable ? 0o755 : 0o644]) else {
                        throw EngineError(.container, .internalFailure, "\(entry.name) couldn't be written.")
                    }
                }
            }
            let app = payload.appendingPathComponent(report.appFolder, isDirectory: true)
            let base = app.resolvingSymlinksInPath().path + "/"
            let walker = manager.enumerator(at: app, includingPropertiesForKeys: [.isSymbolicLinkKey])
            while let item = walker?.nextObject() as? URL {
                guard (try item.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true,
                      item.resolvingSymlinksInPath().path.hasPrefix(base) else {
                    throw EngineError(.container, .internalFailure, "An unpacked file ended up outside the app.")
                }
            }
            guard try Self.digest(package) == report.digest else { throw Self.refuse("The package changed while it was unpacked.") }
            return app
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }
}
