// The Signing engine: the signing plan first. It decides the identifier every part gets for a team before anything
// is signed, reusing the identifiers an earlier installation already has so that its data stays. It creates nothing
// on an account: the caller says which identifiers exist. Full bundle signing comes next, behind the same plan.

import ContinuumCore
import Foundation

public struct SigningEngine: SigningEngineAPI {
    public static let capabilities = [
        EngineCapability(.signing, "plan identifiers", .macOnly, "Decided offline from a package report."),
        EngineCapability(.signing, "prepare bundle", .macOnly, "Unpacked, renamed and checked on the Mac; not signed."),
        EngineCapability(.signing, "sign full bundle", .unavailable, "Needs an owner-authorized signing identity."),
    ]

    public init() {}

    /// `existing`: original identifier → identifier already installed (from an earlier installation's records).
    /// New parts are named `<app>.<TEAM><suffix>`, the scheme the installed Continuum already uses.
    public func plan(_ report: PackageReport, team: String, existing: [String: String]) throws -> [PlannedPart] {
        func refuse(_ why: String) -> EngineError { EngineError(.signing, .identity, why) }
        guard Self.isTeam(team) else { throw refuse("\(team) isn't a team identifier.") }
        let app = report.app
        let signable = report.parts.filter { $0.kind != .framework }
        for part in signable where part.kind == .appExtension && !part.identifier.hasPrefix(app.identifier + ".") {
            throw refuse("\(part.path) (\(part.identifier)) isn't named under the app, so it can't be renamed with it.")
        }
        let host = existing[app.identifier] ?? "\(app.identifier).\(team)"
        var planned: [PlannedPart] = []
        for part in signable {
            let suffix = String(part.identifier.dropFirst(app.identifier.count))
            let installed = existing[part.identifier] ?? host + suffix
            guard Self.isIdentifier(installed), installed == host || installed.hasPrefix(host + ".") else {
                throw refuse("\(part.path.isEmpty ? "The app" : part.path) would be named \(installed), outside \(host).")
            }
            planned.append(PlannedPart(path: part.path, originalIdentifier: part.identifier, installedIdentifier: installed, profile: nil))
        }
        guard Set(planned.map { $0.installedIdentifier.lowercased() }).count == planned.count else {
            throw refuse("Two parts would get the same identifier.")
        }
        return planned
    }

    static func isTeam(_ text: String) -> Bool {
        text.count == 10 && text.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) }
    }

    static func isIdentifier(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return text.utf8.count <= 155 && parts.count >= 2 && parts.allSatisfy { part in
            !part.isEmpty && part.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" }
        }
    }
}
