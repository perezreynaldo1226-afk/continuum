import Foundation

// Replaces an expired certificate by another one of the same team, without
// changing the identity of the app. It is a decision of its own: an ordinary
// update never changes the certificate. This only reads the values it is given.
// It never revokes or requests a certificate, and never registers an App ID.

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

struct CertificateEvidence {
    let certificate: SigningCertificate
    let account: CertificateSnapshot
    let profiles: [ProfileEvidence]
}

enum CertificateRefusal: Error, Equatable, Hashable {
    case notExpired, sameCertificate, differentTeam, differentCertificate, notListed, accountUnusable
    case missingPrivateKey, notValidNow, incompleteRecord, noVerifiedEntitlements(String)
    // Would change more than the certificate.
    case changesBundles, needsAppID(String)
    case update(UpdateRefusal)
    case profile(String, Problem)
    enum Problem: String { case missing, repeated, team, certificate, device, expired, appGroups, entitlements }
}

struct CertificateRefusals: Error, Equatable { let reasons: Set<CertificateRefusal> }

struct CertificatePlan: Codable, Equatable {
    // The user has to agree to all of them.
    enum Confirmation: Codable, Equatable, Hashable {
        case replaces(old: String, new: String)
        // Apps inside this one were signed with the old certificate as well.
        case signsAppsAgain
        // Another copy on this device keeps the old certificate.
        case leaves(String)
    }

    // Same identifiers and team, and no new App IDs. The release is the one that
    // is installed, or a newer one if that has expired as well.
    let update: UpdatePlan
    let oldSerial: String
    let certificate: String // Fingerprint.
    // What the installed bundles have now, by identifier.
    let entitlements: [String: Set<String>]
    let confirmations: Set<Confirmation>

    static func make(release: VerifiedRelease, installed: InstalledCopy, oldCertificateExpiresAt: Date, entitlements: [String: Set<String>],
                     certificate: SigningCertificate, account: CertificateSnapshot, portal: PortalSnapshot, now: Date) throws -> CertificatePlan {
        var refusals = refusals(of: certificate, account, team: installed.identity.team, now: now)
        if oldCertificateExpiresAt > now { refusals.insert(.notExpired) }
        if certificate.serial == installed.certificateSerial { refusals.insert(.sameCertificate) }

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
        for bundle in old.bundles where !bundle.usesHostProfile && entitlements[bundle.identifier]?.isEmpty != false {
            refusals.insert(.noVerifiedEntitlements(bundle.identifier))
        }
        if let plan {
            plan.registrations.forEach { refusals.insert(.needsAppID($0)) }
            if plan.target.bundles != old.bundles { refusals.insert(.changesBundles) }
            if isSame, (plan.target.version, plan.target.build) != (old.version, old.build) { refusals.insert(.incompleteRecord) }
        }
        guard refusals.isEmpty, let plan else { throw CertificateRefusals(reasons: refusals) }
        return CertificatePlan(
            update: UpdatePlan(release: plan.release, previous: old, target: plan.target, certificateSerial: certificate.serial,
                               certificateExpiresAt: certificate.expiresAt, registrations: [], confirmations: []),
            oldSerial: installed.certificateSerial, certificate: certificate.fingerprint, entitlements: entitlements,
            confirmations: Set([.replaces(old: installed.certificateSerial, new: certificate.serial), .signsAppsAgain] + installed.otherCopies.map { .leaves($0) }))
    }

    private static func refusals(of certificate: SigningCertificate, _ account: CertificateSnapshot, team: String, now: Date) -> Set<CertificateRefusal> {
        var result = Set<CertificateRefusal>()
        if certificate.team != team { result.insert(.differentTeam) }
        if certificate.serial.isEmpty || certificate.fingerprint.isEmpty || certificate.publicKey.isEmpty { result.insert(.incompleteRecord) }
        if certificate.privateKeyMatch != certificate.publicKey { result.insert(.missingPrivateKey) }
        if certificate.validFrom > now || certificate.expiresAt <= now { result.insert(.notValidNow) }
        if !account.isCurrent(team, at: now) { result.insert(.accountUnusable) } else if !account.lists(certificate.serial) { result.insert(.notListed) }
        return result
    }

    // Asked again before every step that writes something. The account may have
    // changed, and only now the profiles for the new certificate exist.
    func check(_ evidence: CertificateEvidence, at now: Date) throws {
        let team = update.target.team
        var refusals = Self.refusals(of: evidence.certificate, evidence.account, team: team, now: now)
        if evidence.certificate.serial != update.certificateSerial || evidence.certificate.fingerprint != certificate { refusals.insert(.differentCertificate) }
        for bundle in update.target.bundles where !bundle.usesHostProfile {
            let name = bundle.identifier, found = evidence.profiles.filter { $0.identifier == name }
            func refuse(_ problem: CertificateRefusal.Problem, if condition: Bool) { if condition { refusals.insert(.profile(name, problem)) } }
            refuse(.missing, if: found.isEmpty)
            refuse(.repeated, if: found.count > 1)
            guard found.count == 1 else { continue }
            let profile = found[0]
            refuse(.team, if: profile.team != team)
            refuse(.certificate, if: !profile.certificates.contains(certificate))
            refuse(.device, if: !profile.hasThisDevice)
            refuse(.expired, if: profile.expiresAt <= now)
            // Without the same groups and entitlements, data would be out of reach.
            refuse(.appGroups, if: profile.appGroups != bundle.appGroups)
            refuse(.entitlements, if: !(entitlements[name] ?? []).isSubset(of: profile.entitlements) || entitlements[name]?.isEmpty != false)
        }
        guard refusals.isEmpty else { throw CertificateRefusals(reasons: refusals) }
    }
}
