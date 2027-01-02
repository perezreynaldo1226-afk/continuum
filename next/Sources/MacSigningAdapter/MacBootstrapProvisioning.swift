#if os(macOS)
import AccountEngine
import AppleSignIn
import ConnectEngine
import ContinuumCore
import CryptoKit
import Darwin
import Foundation
import Security
import SigningEngine

public struct MacBootstrapProvisioningCheck: Sendable {
    public let plan: MacBootstrapReview
    public let capacity: MacBootstrapAccountCheck
    fileprivate let session: AccountSessionRef
    fileprivate let certificate: Data
    fileprivate let udid: String
    fileprivate let snapshot: PortalSnapshot

    public var identifier: String { plan.parts[0].installedIdentifier }
}

public enum MacBootstrapProvisioning {
    private static func refuse() -> AccountError { .wrongStep }

    public static func samePlan(_ a: MacBootstrapReview, _ b: MacBootstrapReview) -> Bool {
        a.pin == b.pin && a.report == b.report && a.parts == b.parts && a.identity == b.identity &&
        a.team == b.team && a.device == b.device
    }

    private static func scope(_ plan: MacBootstrapReview) throws -> String {
        try SigningEntitlementPolicy.continuumHostedRoot.validate(parts: plan.parts)
        _ = try SigningEntitlementPolicy.continuumGroups(team: plan.team)
        guard plan.pin.hostedGroupContract,
              try MacBootstrapWorkflow.plan(report: plan.report, pin: plan.pin, team: plan.team) == plan.parts,
              let id = plan.parts.first?.installedIdentifier, id == "org.continuum.next." + plan.team else {
            throw refuse()
        }
        return id
    }

    /// Only public certificate data, never a key or an exported identity.
    private static func localTarget(_ plan: MacBootstrapReview) throws -> (Data, String) {
        let id = try scope(plan)
        guard try LocalSigningInventory.list().contains(plan.identity) else { throw refuse() }
        let query: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let certificates = result as? [SecCertificate] else { throw refuse() }
        let matches = Set(certificates.map { SecCertificateCopyData($0) as Data }.filter {
            Insecure.SHA1.hash(data: $0).map { String(format: "%02x", $0) }.joined() == plan.identity.id
        })
        guard matches.count == 1, let der = matches.first,
              let cert = SecCertificateCreateWithData(nil, der as CFData) else { throw refuse() }
        _ = try Profile.identity(certificate: der, team: plan.team, keyReference: plan.identity.id)
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(cert, SecPolicyCreateWithProperties(kSecPolicyAppleCodeSigning, nil), &trust) == errSecSuccess,
              let trust, SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else { throw refuse() }
        let inventory = MacCoreDeviceInventory()
        let udid = try inventory.provisioningDevice(device: plan.device)
        try inventory.requireFreshTrialTarget(device: plan.device, transport: .usb, profileDevices: [udid], identifier: id)
        return (der, udid)
    }

    public static func check(plan: MacBootstrapReview, session: AccountSessionRef,
                             engine: AccountEngine, portal: AppleAccountPortal) async throws -> MacBootstrapProvisioningCheck {
        #if CONTINUUM_ENABLE_MAC_ACCOUNT_TRIAL && CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL
        _ = try scope(plan)
        let (der, udid) = try await Task.detached(priority: .utility) { try localTarget(plan) }.value
        let snapshot = try await portal.bootstrapSnapshot(session: session, team: plan.team, certificateDER: der, deviceUDID: udid)
        let pending = try await engine.ledger.openRequests()
        let capacity = try MacBootstrapWorkflow.accountCheck(parts: plan.parts, team: plan.team, snapshot: snapshot, pending: pending, now: Date())
        return MacBootstrapProvisioningCheck(plan: plan, capacity: capacity, session: session, certificate: der, udid: udid, snapshot: snapshot)
        #else
        throw refuse()
        #endif
    }

    /// Pure consent and freshness gate; no automatic registration on a changed plan.
    public static func validateConsent(identifier: String, missing: [String], freshMissing: [String],
                                       reviewedAt: Date, now: Date, registration: AccountMutationConsent?,
                                       profile: AccountMutationConsent) throws {
        let age = now.timeIntervalSince(reviewedAt)
        guard age >= 0, age <= 120, missing.isEmpty || missing == [identifier],
              freshMissing == missing,
              valid(profile, action: .provisionProfile, identifier: identifier, now: now) else { throw refuse() }
        if !missing.isEmpty {
            guard let registration, valid(registration, action: .registerAppID, identifier: identifier, now: now) else { throw refuse() }
        } else if registration != nil { throw refuse() }
    }

    private static func valid(_ consent: AccountMutationConsent, action: AccountMutationAction, identifier: String, now: Date) -> Bool {
        let age = now.timeIntervalSince(consent.confirmedAt)
        return consent.ownerConfirmed && consent.action == action && consent.summary == identifier && age >= 0 && age <= 120
    }

    /// Reserve once for the exact App ID/team, not per device or certificate.
    /// A failed/uncertain request is not retried automatically, including after restart.
    public static func reserve(identifier: String, team: String, directory: URL) throws {
        try MacBootstrapRecovery.reserveRegistration(identifier: identifier, team: team, directory: directory)
    }

    /// An unresolved creation can only be reconciled by a fresh, complete
    /// account read showing the exact ID. Never settle absence as success.
    public static func canReconcile(identifier: String, team: String, snapshot: PortalSnapshot,
                                    pending: [AppIDRequest], now: Date) -> Bool {
        let teamPending = pending.filter { $0.team == team }
        return snapshot.isCurrent(team, at: now) && snapshot.identifiers.contains(identifier) &&
            !teamPending.isEmpty && teamPending.allSatisfy {
                $0.state == .unknown && $0.identifier == identifier && snapshot.takenAt > ($0.checkedAt ?? $0.askedAt)
            }
    }

    /// Resume only a v2 reservation for which no profile dispatch was reserved.
    /// No new registration, even if Apple reports the identifier absent.
    public static func canResume(_ check: MacBootstrapProvisioningCheck, phase: MacBootstrapRecovery.Phase) -> Bool {
        phase == .registrationReserved && check.capacity.missing.isEmpty &&
            check.snapshot.identifiers.contains(check.identifier) &&
            check.capacity.unsettled.allSatisfy { $0 == check.identifier }
    }

    private static func settleRegistration(_ checked: MacBootstrapProvisioningCheck, engine: AccountEngine) async throws {
        let pending = try await engine.ledger.openRequests()
        if pending.filter({ $0.team == checked.plan.team }).isEmpty { return }
        guard canReconcile(identifier: checked.identifier, team: checked.plan.team, snapshot: checked.snapshot,
                           pending: pending, now: Date()) else { throw refuse() }
        let found = try await engine.ledger.checkRequests(portal: checked.snapshot, at: Date())
        guard found.contains(checked.identifier) else { throw refuse() }
    }

    @MainActor
    public static func acquire(review: MacBootstrapProvisioningCheck, engine: AccountEngine,
                               portal: AppleAccountPortal, registration: AccountMutationConsent?,
                               profileConsent: AccountMutationConsent, directory: URL,
                               resume: Bool = false, stillSelected: @MainActor () -> Bool) async throws -> MacBootstrapSigningReview {
        #if CONTINUUM_ENABLE_MAC_ACCOUNT_TRIAL && CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL
        let phase = try MacBootstrapRecovery.phase(identifier: review.identifier, team: review.plan.team, directory: directory)
        guard stillSelected(), (resume ? canResume(review, phase: phase) : (phase == .newRequest && review.capacity.canFitAppIDs)) else { throw refuse() }
        let fresh = try await check(plan: review.plan, session: review.session, engine: engine, portal: portal)
        guard stillSelected(), (resume ? canResume(fresh, phase: phase) : fresh.capacity.canFitAppIDs),
              fresh.certificate == review.certificate,
              fresh.udid == review.udid else { throw refuse() }
        try validateConsent(identifier: review.identifier, missing: review.capacity.missing, freshMissing: fresh.capacity.missing,
                            reviewedAt: review.capacity.snapshotAt, now: Date(), registration: registration, profile: profileConsent)
        if resume {
            guard registration == nil, fresh.capacity.missing.isEmpty else { throw refuse() }
        } else {
            try reserve(identifier: review.identifier, team: review.plan.team, directory: directory)
        }
        if let registration {
            _ = try await engine.ensureAppIDsRegistered(session: review.session, team: review.plan.team,
                plannedParts: review.plan.parts, consent: registration, at: Date())
        }
        guard stillSelected() else { throw refuse() }
        let verified = try await check(plan: review.plan, session: review.session, engine: engine, portal: portal)
        guard stillSelected(), verified.capacity.missing.isEmpty, verified.snapshot.identifiers.contains(review.identifier),
              verified.certificate == review.certificate, verified.udid == review.udid,
              valid(profileConsent, action: .provisionProfile, identifier: review.identifier, now: Date()) else { throw refuse() }
        // The shared ledger deliberately leaves a registration pending until
        // a newer portal snapshot proves it exists, even after a positive reply.
        try await settleRegistration(verified, engine: engine)
        let pending = try await engine.ledger.openRequests()
        guard stillSelected(), pending.allSatisfy({ $0.team != review.plan.team }),
              valid(profileConsent, action: .provisionProfile, identifier: review.identifier, now: Date()) else { throw refuse() }
        try MacBootstrapRecovery.reserveProfile(identifier: review.identifier, team: review.plan.team, directory: directory)
        let metadata = try await engine.profile(session: review.session, team: review.plan.team,
            installedIdentifier: review.identifier, devices: [DeviceRecord.ID(review.udid)], consent: profileConsent)
        guard stillSelected(), let bytes = await portal.profileFile(uuid: metadata.uuid) else { throw refuse() }
        let result = try await Task.detached(priority: .utility) {
            try MacBootstrapSigning.review(plan: review.plan, profileBytes: bytes)
        }.value
        guard stillSelected(), result.profile.metadata.uuid == metadata.uuid,
              result.profile.certificates.contains(review.certificate),
              result.profile.devices.filter({ $0.caseInsensitiveCompare(review.udid) == .orderedSame }).count == 1 else { throw refuse() }
        try await Task.detached(priority: .utility) {
            try MacBootstrapRecovery.save(result, directory: directory)
        }.value
        return result
        #else
        throw refuse()
        #endif
    }
}
#endif
