// Signing preparation: gives each planned part its installed identifier and removes the old signatures, so the
// folder is exactly what will be signed. Nothing is signed here, and no account is used.

import ContinuumCore
import Foundation

public struct PreparedBundle: Equatable, Sendable {
    public let app: URL
    public let parts: [PlannedPart]
    /// Old signature files that were removed, relative to the app folder.
    public let removed: [String]
}

extension SigningEngine {
    public func prepare(app: URL, report: PackageReport, plan: [PlannedPart]) throws -> PreparedBundle {
        func refuse(_ why: String) -> EngineError { EngineError(.signing, .identity, why) }
        let signable = report.parts.filter { $0.kind != .framework }
        guard plan.map(\.path) == signable.map(\.path),
              zip(plan, signable).allSatisfy({ $0.originalIdentifier == $1.identifier }) else {
            throw refuse("The plan doesn't match the package.")
        }
        let manager = FileManager.default
        var removed: [String] = []
        for part in report.parts {
            let folder = part.path.isEmpty ? app : app.appendingPathComponent(part.path)
            for name in ["_CodeSignature", "embedded.mobileprovision"] {
                let url = folder.appendingPathComponent(name)
                if manager.fileExists(atPath: url.path) {
                    try manager.removeItem(at: url)
                    removed.append(part.path.isEmpty ? name : part.path + "/" + name)
                }
            }
        }
        for part in plan {
            let url = (part.path.isEmpty ? app : app.appendingPathComponent(part.path)).appendingPathComponent("Info.plist")
            var format = PropertyListSerialization.PropertyListFormat.binary
            guard var info = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: &format) as? [String: Any],
                  info["CFBundleIdentifier"] as? String == part.originalIdentifier else {
                throw refuse("\(part.path.isEmpty ? "The app" : part.path) isn't the part the plan was made for.")
            }
            info["CFBundleIdentifier"] = part.installedIdentifier
            try PropertyListSerialization.data(fromPropertyList: info, format: format, options: 0).write(to: url, options: .atomic)
        }
        try verifyPrepared(app: app, plan: plan)
        return PreparedBundle(app: app, parts: plan, removed: removed.sorted())
    }

    /// Reads the folder back: every planned part has exactly its installed identifier and no old signature.
    public func verifyPrepared(app: URL, plan: [PlannedPart]) throws {
        for part in plan {
            let folder = part.path.isEmpty ? app : app.appendingPathComponent(part.path)
            let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: folder.appendingPathComponent("Info.plist")),
                                                                  format: nil) as? [String: Any]
            guard info?["CFBundleIdentifier"] as? String == part.installedIdentifier else {
                throw EngineError(.signing, .identity, "\(part.path.isEmpty ? "The app" : part.path) doesn't have its planned identifier.")
            }
            guard !FileManager.default.fileExists(atPath: folder.appendingPathComponent("_CodeSignature").path) else {
                throw EngineError(.signing, .identity, "\(part.path.isEmpty ? "The app" : part.path) still has an old signature.")
            }
        }
    }
}
