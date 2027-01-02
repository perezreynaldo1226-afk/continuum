// Continuum Next — AccountEngine: Shared contracts, consent gates, and portal snapshots.
//
// Reuses `PortalSnapshot` semantics from `qualification/phase4/UpdatePlan.swift`
// and aligns with `ContinuumCore` (`SigningIdentityRef`, `ProfileMetadata`, `DeviceRecord`).
// Holds references only — never raw passwords, tokens, or private keys.

import ContinuumCore
import Foundation

public enum AccountError: Error, Equatable, Sendable {
    case consentRequired(AccountMutationAction)
    case signInBlockedUntilReviewed
    case sessionExpired
    case twoFactorRequired
    case ambiguousRequest(identifier: String)
    case portalUnusable
    case notEnoughAppIDs
    case wrongStep
    case unreadable
    case tooLarge
    case notFound
    case portalRejected(AccountDiagnostic)
}

/// Mockable Apple Developer Portal client interface (no real network or Apple account calls).
public protocol AccountPortalClient: Sendable {
    func signIn(account: AccountRef, consent: AccountMutationConsent, at now: Date) async throws -> AccountSignInResult
    func submitTwoFactor(challengeID: String, code: String, at now: Date) async throws -> AccountSessionRef
    func restoreSession(account: AccountRef, at now: Date) async throws -> AccountSessionRef?
    func signOut(_ session: AccountSessionRef) async
    func fetchTeams(session: AccountSessionRef) async throws -> [TeamRecord]
    func fetchPortalSnapshot(session: AccountSessionRef, team: String, at now: Date) async throws -> PortalSnapshot
    func listCertificates(session: AccountSessionRef, team: String) async throws -> [SigningIdentityRef]
    func requestCertificate(
        session: AccountSessionRef,
        team: String,
        keyReference: String,
        consent: AccountMutationConsent
    ) async throws -> SigningIdentityRef
    func revokeCertificate(
        session: AccountSessionRef,
        team: String,
        serial: String,
        consent: AccountMutationConsent
    ) async throws
    func registerAppID(
        session: AccountSessionRef,
        team: String,
        identifier: String,
        name: String,
        consent: AccountMutationConsent
    ) async throws
    func fetchProfile(
        session: AccountSessionRef,
        team: String,
        installedIdentifier: String,
        devices: [DeviceRecord.ID],
        consent: AccountMutationConsent
    ) async throws -> ProfileMetadata
}

public extension AccountPortalClient {
    func restoreSession(account: AccountRef, at now: Date) async throws -> AccountSessionRef? {
        nil
    }

    func signOut(_ session: AccountSessionRef) async {}
}
