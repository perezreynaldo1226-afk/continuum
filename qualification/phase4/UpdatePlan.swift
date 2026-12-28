import CryptoKit
import Foundation

// Decides whether an update can keep the identity of the installed app, and
// what it would cost. It only reads the values it is given.

struct InstalledBundle: Codable, Equatable {
    let role: UpdateRole
    let identifier: String
    let appGroups: Set<String>
    // Signed with the app's own profile, so it needs no App ID of its own.
    let usesHostProfile: Bool
}

struct InstalledCopy {
    let variant: UpdateVariant
    let team: String
    let certificateSerial: String
    let sequence: Int
    let bundles: [InstalledBundle]
    // Identifiers of the other copies on this device.
    let otherCopies: Set<String>
}

struct UpdateSigner {
    let team: String
    let certificateSerial: String
    let hasPrivateKey: Bool
    let expiresAt: Date
}

struct PortalSnapshot {
    static let maxAge: TimeInterval = 300
    let team: String
    let takenAt: Date
    // Every page was read.
    let isComplete: Bool
    let identifiers: [String]
    // How many App IDs can still be registered. nil when not reported.
    let remaining: Int?

    func contains(_ identifier: String) -> Bool { identifiers.contains { $0.lowercased() == identifier.lowercased() } }
}

enum UpdateRefusal: Error, Equatable, Hashable {
    case alreadyInstalled, downgrade, wrongVariant, incompleteRecord
    case differentTeam, differentCertificate, missingPrivateKey, certificateExpired
    case removesLiveProcess, identifierTaken(String), invalidIdentifier(String)
    case portalUnusable, ambiguousPortal, capacityUnknown
    case notEnoughAppIDs(needed: Int, remaining: Int)
}

struct UpdateRefusals: Error, Equatable { let reasons: Set<UpdateRefusal> }

struct UpdatePlan: Codable, Equatable {
    // Things the user has to agree to first. An ordinary update has none.
    enum Confirmation: Codable, Equatable, Hashable {
        case registers(String), adds(UpdateRole), removes(UpdateRole)
    }

    let release: AcceptedRelease
    let version: String
    let build: String
    let previousSequence: Int
    let team: String
    let certificateSerial: String
    let bundles: [InstalledBundle]
    let registrations: [String]
    let confirmations: Set<Confirmation>

    // There is no uninstall step: the new version always goes over the old one.
    static func make(release: VerifiedRelease, installed: InstalledCopy, signer: UpdateSigner,
                     portal: PortalSnapshot, now: Date) throws -> UpdatePlan {
        let manifest = release.manifest
        var refusals = Set<UpdateRefusal>()
        let roles = Set(installed.bundles.map(\.role))
        guard let host = installed.bundles.first(where: { $0.role == .host }), roles.count == installed.bundles.count,
              !host.usesHostProfile, !installed.team.isEmpty, !installed.certificateSerial.isEmpty else {
            throw UpdateRefusals(reasons: [.incompleteRecord])
        }

        if manifest.sequence == installed.sequence { refusals.insert(.alreadyInstalled) }
        if manifest.sequence < installed.sequence { refusals.insert(.downgrade) }
        if manifest.variant != installed.variant { refusals.insert(.wrongVariant) }
        // A renewed or replaced certificate is a separate decision, never a
        // side effect of an update.
        if signer.team != installed.team { refusals.insert(.differentTeam) }
        if signer.certificateSerial != installed.certificateSerial { refusals.insert(.differentCertificate) }
        if !signer.hasPrivateKey { refusals.insert(.missingPrivateKey) }
        if signer.expiresAt <= now { refusals.insert(.certificateExpired) }

        var bundles: [InstalledBundle] = []
        var confirmations = Set<Confirmation>()
        for bundle in manifest.bundles.sorted(by: { $0.role < $1.role }) {
            if let old = installed.bundles.first(where: { $0.role == bundle.role }) {
                bundles.append(old)
            } else {
                // Follows the installed name, and gets an App ID of its own only after asking.
                bundles.append(.init(role: bundle.role, identifier: host.identifier + manifest.suffix(of: bundle),
                                     appGroups: host.appGroups, usesHostProfile: false))
                confirmations.insert(.adds(bundle.role))
            }
        }
        for role in roles.subtracting(manifest.bundles.map(\.role)) {
            if role == .liveProcess { refusals.insert(.removesLiveProcess) }
            confirmations.insert(.removes(role))
        }
        var names = Set<String>()
        let others = Set(installed.otherCopies.map { $0.lowercased() })
        for bundle in bundles {
            let name = bundle.identifier.lowercased()
            if !isUpdateIdentifier(bundle.identifier) { refusals.insert(.invalidIdentifier(bundle.identifier)) }
            if !names.insert(name).inserted || others.contains(name) { refusals.insert(.identifierTaken(bundle.identifier)) }
        }

        // Counted from the account itself, not from what the device remembers.
        var registrations: [String] = []
        let age = now.timeIntervalSince(portal.takenAt)
        if !portal.isComplete || portal.team != installed.team || age < 0 || age > PortalSnapshot.maxAge {
            refusals.insert(.portalUnusable)
        } else if Set(portal.identifiers.map { $0.lowercased() }).count != portal.identifiers.count {
            refusals.insert(.ambiguousPortal)
        } else {
            registrations = bundles.filter { !$0.usesHostProfile && !portal.contains($0.identifier) }.map(\.identifier)
            if !registrations.isEmpty {
                if let remaining = portal.remaining {
                    if remaining < registrations.count { refusals.insert(.notEnoughAppIDs(needed: registrations.count, remaining: remaining)) }
                } else { refusals.insert(.capacityUnknown) }
            }
        }
        confirmations.formUnion(registrations.map { .registers($0) })
        guard refusals.isEmpty else { throw UpdateRefusals(reasons: refusals) }
        return UpdatePlan(release: release.accepted, version: manifest.version, build: manifest.build,
                          previousSequence: installed.sequence, team: installed.team,
                          certificateSerial: installed.certificateSerial, bundles: bundles,
                          registrations: registrations, confirmations: confirmations)
    }
}
