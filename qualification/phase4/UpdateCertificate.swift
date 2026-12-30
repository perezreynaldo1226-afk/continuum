import Foundation

// Replaces a certificate that has expired, or will within a week, by another
// one of the same team, without changing the identity of the app. It is a decision of its own: an ordinary
// update never changes the certificate. This only reads the values it is given.
// It never revokes or requests a certificate, and never registers an App ID.
// An app that no longer opens cannot do this, and needs help from outside.

// Names one certificate. The serial number alone is not enough.
struct CertificateIdentity: Codable, Equatable, Hashable {
    let team: String
    let serial: String
    // SHA-256 of the whole certificate.
    let fingerprint: String

    var isComplete: Bool { !team.isEmpty && !serial.isEmpty && !fingerprint.isEmpty }
}

// Read from the signature of the installed app, not from what was saved about it.
struct InstalledCertificate: Codable, Equatable {
    let identity: CertificateIdentity
    let expiresAt: Date
}

struct SigningCertificate: Equatable {
    let team: String
    let serial: String
    // SHA-256 of the whole certificate.
    let fingerprint: String
    let validFrom: Date
    let expiresAt: Date
    // SHA-256 of the public key in the certificate, and of the one that belongs
    // to the private key on this device. nil without a private key.
    let publicKey: String
    let privateKeyMatch: String?

    var identity: CertificateIdentity { .init(team: team, serial: serial, fingerprint: fingerprint) }
}

// The certificates of the account, read just now. A revoked one is not listed.
struct CertificateSnapshot: Equatable {
    let team: String
    let takenAt: Date
    let isComplete: Bool
    let serials: [String]

    func lists(_ serial: String) -> Bool { serials.filter { $0 == serial }.count == 1 }
    func isCurrent(_ team: String, at now: Date) -> Bool {
        let age = now.timeIntervalSince(takenAt)
        return isComplete && self.team == team && age >= 0 && age <= PortalSnapshot.maxAge
    }
}

// What a provisioning profile says, after its own signature was checked.
struct ProfileEvidence: Equatable {
    let team: String
    let identifier: String
    let certificates: Set<String> // Fingerprints.
    let hasThisDevice: Bool
    let expiresAt: Date
    let appGroups: Set<String>
    // Every other entitlement that matters to stored data, as "name=value".
    let entitlements: Set<String>
}

// What one bundle of the finished upload is really signed with.
struct SignedBundle: Equatable {
    let identifier: String
    let certificate: CertificateIdentity
    let appGroups: Set<String>
    let entitlements: Set<String>
}

struct CertificateEvidence {
    // nil if it could not be read.
    let installed: InstalledCertificate?
    let certificate: SigningCertificate
    let account: CertificateSnapshot
    let profiles: [ProfileEvidence]
    // Read back from the upload. There is none before signing.
    var signed: [SignedBundle] = []
}

enum CertificateRefusal: Error, Equatable, Hashable {
    case tooEarly, expiresSooner, installedUnknown, sameCertificate, differentTeam, differentCertificate, notListed, accountUnusable
    case missingPrivateKey, notValidNow, incompleteRecord, noVerifiedEntitlements(String)
    // Would change more than the certificate.
    case changesBundles, needsAppID(String)
    case update(UpdateRefusal)
    // By the bundle that it is about, also when the profile is the one of the app.
    case profile(String, Problem)
    case signed(String, Problem)
    enum Problem: String { case missing, repeated, unexpected, team, certificate, device, expired, appGroups, entitlements }
}

struct CertificateRefusals: Error, Equatable { let reasons: Set<CertificateRefusal> }

struct CertificatePlan: Codable, Equatable {
    // How long before the expiry the user may already ask for it.
    static let window: TimeInterval = 7 * 24 * 60 * 60

    // The user has to agree to all of them.
    enum Confirmation: Codable, Equatable, Hashable {
        case replaces(old: String, new: String)
        // The old one still works.
        case beforeExpiry
        // Apps inside this one were signed with the old certificate as well.
        case signsAppsAgain
        // Another copy on this device keeps the old certificate.
        case leaves(String)
        // Only for a repair, see `makeRepair`.
        case registers(String)
    }

    // Same identifiers and team, and no new App IDs. The release is the one that
    // is installed, or a newer one if that has expired as well.
    let update: UpdatePlan
    let old: InstalledCertificate
    let new: CertificateIdentity
    // What the installed bundles have now, by identifier. Read from each bundle,
    // also if it uses the profile of the app.
    let entitlements: [String: Set<String>]
    let confirmations: Set<Confirmation>

    static func make(release: VerifiedRelease, installed: InstalledCopy, installedCertificate: InstalledCertificate?, entitlements: [String: Set<String>],
                     certificate: SigningCertificate, account: CertificateSnapshot, portal: PortalSnapshot, now: Date) throws -> CertificatePlan {
        try make(release: release, installed: installed, installedCertificate: installedCertificate, entitlements: entitlements,
                 certificate: certificate, account: account, portal: portal, isRepair: false, now: now)
    }

    // For an app that no longer opens. It can keep its certificate, or replace
    // one that is still valid but whose private key is out of reach. App IDs of
    // a free account expire after a week, so the same ones may have to be
    // registered again. Everything else has to stay the same here as well.
    static func makeRepair(release: VerifiedRelease, installed: InstalledCopy, installedCertificate: InstalledCertificate?, entitlements: [String: Set<String>],
                           certificate: SigningCertificate, account: CertificateSnapshot, portal: PortalSnapshot, now: Date) throws -> CertificatePlan {
        try make(release: release, installed: installed, installedCertificate: installedCertificate, entitlements: entitlements,
                 certificate: certificate, account: account, portal: portal, isRepair: true, now: now)
    }

    private static func make(release: VerifiedRelease, installed: InstalledCopy, installedCertificate: InstalledCertificate?, entitlements: [String: Set<String>],
                             certificate: SigningCertificate, account: CertificateSnapshot, portal: PortalSnapshot, isRepair: Bool, now: Date) throws -> CertificatePlan {
        var refusals = refusals(of: certificate, account, team: installed.identity.team, now: now)
        let current = installedCertificate, isValid = current.map { $0.expiresAt > now } ?? false
        let isKept = isRepair && current?.identity == certificate.identity && certificate.serial == installed.certificateSerial
        if let current, current.identity.isComplete {
            if current.identity.serial != installed.certificateSerial || current.identity.team != installed.identity.team { refusals.insert(.incompleteRecord) }
            if !isRepair, current.expiresAt.timeIntervalSince(now) > window { refusals.insert(.tooEarly) }
            if !isRepair, isValid, certificate.expiresAt <= current.expiresAt { refusals.insert(.expiresSooner) }
            if !isKept, certificate.fingerprint == current.identity.fingerprint { refusals.insert(.sameCertificate) }
        } else { refusals.insert(.installedUnknown) }
        if !isKept, certificate.serial == installed.certificateSerial { refusals.insert(.sameCertificate) }

        // The ordinary plan decides everything else. For the release that is
        // installed already, it is asked as if the previous one was.
        let old = installed.identity, isSame = release.manifest.sequence == old.sequence
        let before = CopyIdentity(sequence: isSame ? old.sequence - 1 : old.sequence, version: old.version, build: old.build, team: old.team, bundles: old.bundles)
        let copy = InstalledCopy(variant: installed.variant, identity: before, certificateSerial: certificate.serial, otherCopies: installed.otherCopies)
        let signer = UpdateSigner(team: certificate.team, certificateSerial: certificate.serial, hasPrivateKey: true, expiresAt: certificate.expiresAt)
        var plan: UpdatePlan?
        do { plan = try UpdatePlan.make(release: release, installed: copy, signer: signer, portal: portal, now: now) } catch let error as UpdateRefusals {
            // The certificate itself has reasons of its own above.
            refusals.formUnion(error.reasons.subtracting([.differentTeam, .certificateExpired]).map { .update($0) })
        }
        if installed.certificateSerial.isEmpty { refusals.insert(.incompleteRecord) }
        for bundle in old.bundles where entitlements[bundle.identifier]?.isEmpty != false {
            refusals.insert(.noVerifiedEntitlements(bundle.identifier))
        }
        if let plan {
            if !isRepair { plan.registrations.forEach { refusals.insert(.needsAppID($0)) } }
            if plan.target.bundles != old.bundles { refusals.insert(.changesBundles) }
            if isSame, (plan.target.version, plan.target.build) != (old.version, old.build) { refusals.insert(.incompleteRecord) }
        }
        guard refusals.isEmpty, let plan, let current else { throw CertificateRefusals(reasons: refusals) }
        let changes = isKept ? [] : [.replaces(old: installed.certificateSerial, new: certificate.serial), .signsAppsAgain] + (isValid ? [.beforeExpiry] : []) + installed.otherCopies.map { Confirmation.leaves($0) }
        return CertificatePlan(
            update: UpdatePlan(release: plan.release, previous: old, target: plan.target, certificateSerial: certificate.serial,
                               certificateExpiresAt: certificate.expiresAt, registrations: plan.registrations, confirmations: []),
            old: current, new: certificate.identity, entitlements: entitlements,
            confirmations: Set(changes + plan.registrations.map { .registers($0) }))
    }

    static func refusals(of certificate: SigningCertificate, _ account: CertificateSnapshot, team: String, now: Date) -> Set<CertificateRefusal> {
        var result = Set<CertificateRefusal>()
        if certificate.team != team { result.insert(.differentTeam) }
        if certificate.serial.isEmpty || certificate.fingerprint.isEmpty || certificate.publicKey.isEmpty { result.insert(.incompleteRecord) }
        if certificate.privateKeyMatch != certificate.publicKey { result.insert(.missingPrivateKey) }
        if certificate.validFrom > now || certificate.expiresAt <= now { result.insert(.notValidNow) }
        if !account.isCurrent(team, at: now) { result.insert(.accountUnusable) } else if !account.lists(certificate.serial) { result.insert(.notListed) }
        return result
    }

    // Asked again before every step that writes something. The account may have
    // changed, and only now the profiles for the new certificate exist. Before
    // installing, the finished upload is looked at as well.
    func check(_ evidence: CertificateEvidence, at now: Date, isSigned: Bool) throws {
        var refusals = Self.refusals(update.target, new, entitlements, evidence, now: now, isSigned: isSigned)
        if evidence.installed != old { refusals.insert(.installedUnknown) }
        guard refusals.isEmpty else { throw CertificateRefusals(reasons: refusals) }
    }

    // Whether these bundles can be, or really are, signed with this certificate.
    // A first installation asks the same, without anything installed before.
    static func refusals(_ target: CopyIdentity, _ new: CertificateIdentity, _ entitlements: [String: Set<String>], _ evidence: CertificateEvidence,
                         now: Date, isSigned: Bool) -> Set<CertificateRefusal> {
        let team = target.team, bundles = target.bundles
        var refusals = Self.refusals(of: evidence.certificate, evidence.account, team: team, now: now)
        if evidence.certificate.identity != new { refusals.insert(.differentCertificate) }
        let host = bundles.first { $0.role == .host }?.identifier
        for bundle in bundles {
            // An extension can be covered by the profile of the app. It keeps
            // entitlements of its own, and that profile has to allow them.
            let name = bundle.identifier, isShared = bundle.usesHostProfile, needed = entitlements[name] ?? []
            let found = evidence.profiles.filter { $0.identifier == (isShared ? host : name) }
            func refuse(_ problem: CertificateRefusal.Problem, if condition: Bool) { if condition { refusals.insert(.profile(name, problem)) } }
            refuse(.missing, if: found.isEmpty)
            refuse(.repeated, if: found.count > 1)
            if found.count == 1 {
                let profile = found[0]
                refuse(.team, if: profile.team != team)
                refuse(.certificate, if: !profile.certificates.contains(new.fingerprint))
                refuse(.device, if: !profile.hasThisDevice)
                refuse(.expired, if: profile.expiresAt <= now)
                // Without the same groups and entitlements, data would be out of reach.
                refuse(.appGroups, if: isShared ? !bundle.appGroups.isSubset(of: profile.appGroups) : profile.appGroups != bundle.appGroups)
                refuse(.entitlements, if: needed.isEmpty || !needed.isSubset(of: profile.entitlements))
            }
            guard isSigned else { continue }
            let signed = evidence.signed.filter { $0.identifier == name }
            func refuseSigned(_ problem: CertificateRefusal.Problem, if condition: Bool) { if condition { refusals.insert(.signed(name, problem)) } }
            refuseSigned(.missing, if: signed.isEmpty)
            refuseSigned(.repeated, if: signed.count > 1)
            guard signed.count == 1 else { continue }
            refuseSigned(.certificate, if: signed[0].certificate != new)
            refuseSigned(.appGroups, if: signed[0].appGroups != bundle.appGroups)
            // Nothing is lost, and nothing is added that the profile does not allow.
            refuseSigned(.entitlements, if: !needed.isSubset(of: signed[0].entitlements)
                || (found.count == 1 && !signed[0].entitlements.isSubset(of: found[0].entitlements)))
        }
        if isSigned {
            for name in Set(evidence.signed.map(\.identifier)).subtracting(bundles.map(\.identifier)) { refusals.insert(.signed(name, .unexpected)) }
        }
        return refusals
    }
}
