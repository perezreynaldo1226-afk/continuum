// Continuum Next — AccountEngine: Shared contracts, consent gates, and portal snapshots.
//
// Reuses `PortalSnapshot` semantics from `qualification/phase4/UpdatePlan.swift`
// and aligns with `ContinuumCore` (`SigningIdentityRef`, `ProfileMetadata`, `DeviceRecord`).
// Holds references only — never raw passwords, tokens, or private keys.

import ContinuumCore
import Foundation

public struct AccountRef: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let displayLabel: String

    public init(id: String, displayLabel: String) {
        self.id = id
        self.displayLabel = displayLabel
    }
}

public struct TeamRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let isFreeAccount: Bool

    public init(id: String, name: String, isFreeAccount: Bool) {
        self.id = id
        self.name = name
        self.isFreeAccount = isFreeAccount
    }
}

public struct AccountSessionRef: Codable, Equatable, Sendable {
    public let account: AccountRef
    public let sessionID: String
    public let issuedAt: Date
    public let expiresAt: Date

    public init(account: AccountRef, sessionID: String, issuedAt: Date, expiresAt: Date) {
        self.account = account
        self.sessionID = sessionID
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
    }

    public func isValid(at now: Date) -> Bool {
        now >= issuedAt && now < expiresAt
    }
}

public enum AccountMutationAction: String, Codable, Equatable, Sendable {
    case signIn
    case createCertificate
    case revokeCertificate
    case registerAppID
    case provisionProfile
}

/// Explicit owner confirmation required before any account-mutating portal call.
public struct AccountMutationConsent: Codable, Equatable, Sendable {
    public let action: AccountMutationAction
    public let summary: String
    public let ownerConfirmed: Bool
    public let confirmedAt: Date

    public init(
        action: AccountMutationAction,
        summary: String,
        ownerConfirmed: Bool,
        confirmedAt: Date
    ) {
        self.action = action
        self.summary = summary
        self.ownerConfirmed = ownerConfirmed
        self.confirmedAt = confirmedAt
    }
}

/// Point-in-time snapshot of a team's registered App IDs from the Developer Portal.
/// Adapted from `qualification/phase4/UpdatePlan.swift`.
public struct PortalSnapshot: Codable, Equatable, Sendable {
    public static let maxAge: TimeInterval = 300

    public let team: String
    public let takenAt: Date
    public let isComplete: Bool
    public let identifiers: [String]
    /// Remaining App IDs in the rolling window; `nil` when not reported.
    public let remaining: Int?

    public init(
        team: String,
        takenAt: Date,
        isComplete: Bool,
        identifiers: [String],
        remaining: Int?
    ) {
        self.team = team
        self.takenAt = takenAt
        self.isComplete = isComplete
        self.identifiers = identifiers
        self.remaining = remaining
    }

    /// A complete, non-duplicated list for the target team read within `maxAge` seconds.
    public func isCurrent(_ team: String, at now: Date) -> Bool {
        let age = now.timeIntervalSince(takenAt)
        return isComplete
            && self.team == team
            && age >= 0
            && age <= Self.maxAge
            && Set(identifiers.map { $0.lowercased() }).count == identifiers.count
    }

    public func contains(_ identifier: String) -> Bool {
        identifiers.contains { $0.lowercased() == identifier.lowercased() }
    }
}

public enum AccountSignInResult: Equatable, Sendable {
    case authenticated(AccountSessionRef)
    case twoFactorRequired(challengeID: String)
}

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

/// Candidate shared contract for `ContinuumCore` (proposed on PR #99).
public protocol AccountEngineAPI: Sendable {
    func teams(session: AccountSessionRef) async throws -> [TeamRecord]
    func portalSnapshot(session: AccountSessionRef, team: String, at now: Date) async throws -> PortalSnapshot
    func certificates(session: AccountSessionRef, team: String) async throws -> [SigningIdentityRef]
    func profile(
        session: AccountSessionRef,
        team: String,
        installedIdentifier: String,
        devices: [DeviceRecord.ID],
        consent: AccountMutationConsent
    ) async throws -> ProfileMetadata
}
