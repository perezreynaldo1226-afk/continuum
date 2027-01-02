// Continuum Next — AccountEngine: Consent-gated Apple account, certificate, App ID,
// and provisioning profile coordinator + offline mock portal client.
//
// SECURITY & SAFETY:
// - Holds references only (`AccountRef`, `AccountSessionRef`, `SigningIdentityRef`, `ProfileMetadata`),
//   never raw passwords, Apple tokens, or private keys.
// - Every mutating operation requires explicit `AccountMutationConsent(ownerConfirmed: true)`.
// - No live Apple Developer Portal network calls exist in this target; real portal
//   adapters require separate owner authorization.

import ContinuumCore
import Foundation

public actor AccountEngine: AccountEngineAPI {
    public static let capabilities: [EngineCapability] = [
        EngineCapability(.account, "GSA SRP sign-in & 2FA", .macOnly, "Authenticates via private Anisette server in tests; builds for iOS."),
        EngineCapability(.account, "App ID & profile provisioning", .macOnly, "Tracks 7-day App ID budget and fetches profiles with owner consent."),
        EngineCapability(.account, "live Apple portal session", .unavailable, "Awaiting owner-authorized live server run."),
    ]

    private let portalClient: any AccountPortalClient
    public let ledger: AccountLedgerStore
    public let attemptGuard: SignInAttemptGuard?
    private var activePreviousGuardState: SignInAttemptGuard.State?

    public init(
        portalClient: any AccountPortalClient,
        ledger: AccountLedgerStore,
        attemptGuard: SignInAttemptGuard? = nil
    ) {
        self.portalClient = portalClient
        self.ledger = ledger
        self.attemptGuard = attemptGuard
    }

    private func requireConsent(_ consent: AccountMutationConsent, expected: AccountMutationAction) throws {
        guard consent.ownerConfirmed, consent.action == expected else {
            throw AccountError.consentRequired(expected)
        }
    }

    private func requireValidSession(_ session: AccountSessionRef, at now: Date) throws {
        guard session.isValid(at: now) else {
            throw AccountError.sessionExpired
        }
    }

    // MARK: - Authentication (Consent-Gated)

    public func signIn(
        account: AccountRef,
        consent: AccountMutationConsent,
        at now: Date = Date()
    ) async throws -> AccountSignInResult {
        try requireConsent(consent, expected: .signIn)
        let prev = try await attemptGuard?.begin(consent: consent)
        activePreviousGuardState = prev

        do {
            let result = try await portalClient.signIn(account: account, consent: consent, at: now)
            switch result {
            case .authenticated:
                if let prev {
                    _ = try await attemptGuard?.finish(previousState: prev, outcome: .succeeded)
                }
                activePreviousGuardState = nil
            case .twoFactorRequired:
                // Keep guard `.pending` until submitTwoFactor completes or fails.
                break
            }
            return result
        } catch let accountError as AccountError {
            if let prev {
                let outcome = Self.guardOutcome(for: accountError)
                _ = try? await attemptGuard?.finish(previousState: prev, outcome: outcome)
                activePreviousGuardState = nil
            }
            throw accountError
        } catch {
            if let prev {
                _ = try? await attemptGuard?.finish(previousState: prev, outcome: .uncertainOrOtherFailure)
                activePreviousGuardState = nil
            }
            throw error
        }
    }

    private static func guardOutcome(for error: AccountError) -> SignInAttemptGuard.Outcome {
        guard case .portalRejected(let diag) = error else {
            return .uncertainOrOtherFailure
        }
        switch diag.category {
        case .userCancelled:
            return .cancelledBeforeSend
        case .anisette, .network:
            return diag.retrySafety == .neverAutoRetry ? .uncertainOrOtherFailure : .preAccountUnavailable
        case .credentials where diag.typedCode == "incorrectcredentials":
            return .confirmedWrongPasswordFirstProof
        default:
            return .uncertainOrOtherFailure
        }
    }

    public func submitTwoFactor(
        challengeID: String,
        code: String,
        at now: Date = Date()
    ) async throws -> AccountSessionRef {
        do {
            let session = try await portalClient.submitTwoFactor(challengeID: challengeID, code: code, at: now)
            if let prev = activePreviousGuardState {
                _ = try await attemptGuard?.finish(previousState: prev, outcome: .succeeded)
                activePreviousGuardState = nil
            }
            return session
        } catch AccountError.twoFactorRequired {
            // Wrong/malformed code: keep guard `.pending` while challenge remains active.
            throw AccountError.twoFactorRequired
        } catch {
            if let prev = activePreviousGuardState {
                _ = try? await attemptGuard?.finish(previousState: prev, outcome: .uncertainOrOtherFailure)
                activePreviousGuardState = nil
            }
            throw error
        }
    }

    public func restoreSession(account: AccountRef, at now: Date = Date()) async throws -> AccountSessionRef? {
        try await portalClient.restoreSession(account: account, at: now)
    }

    public func signOut(_ session: AccountSessionRef) async {
        await portalClient.signOut(session)
    }

    // MARK: - Read-Only Portal Queries

    public func teams(session: AccountSessionRef) async throws -> [TeamRecord] {
        try await teams(session: session, at: Date())
    }

    public func teams(session: AccountSessionRef, at now: Date) async throws -> [TeamRecord] {
        try requireValidSession(session, at: now)
        return try await portalClient.fetchTeams(session: session)
    }

    public func portalSnapshot(session: AccountSessionRef, team: String, at now: Date) async throws -> PortalSnapshot {
        try requireValidSession(session, at: now)
        return try await portalClient.fetchPortalSnapshot(session: session, team: team, at: now)
    }

    public func certificates(session: AccountSessionRef, team: String) async throws -> [SigningIdentityRef] {
        try await certificates(session: session, team: team, at: Date())
    }

    public func certificates(session: AccountSessionRef, team: String, at now: Date) async throws -> [SigningIdentityRef] {
        try requireValidSession(session, at: now)
        return try await portalClient.listCertificates(session: session, team: team)
    }

    // MARK: - Advisory Budget & Consent-Gated App ID Registration

    public func estimateBudget(
        session: AccountSessionRef,
        team: String,
        report: PackageReport,
        plannedParts: [PlannedPart],
        flow: AccountLedgerStore.Flow = .install,
        isReplacement: Bool = false,
        activeHostAppsOnDevice: Int = 0,
        maxActiveAppSlots: Int = AccountLimits.freeAccountActiveAppLimit,
        at now: Date
    ) async throws -> AppIDBudgetEstimate {
        try requireValidSession(session, at: now)
        let snapshot = try await portalClient.fetchPortalSnapshot(session: session, team: team, at: now)
        let reservations = try await ledger.reservations(besides: flow)
        let request = AppIDBudgetRequest(
            team: team,
            report: report,
            plannedParts: plannedParts,
            isReplacement: isReplacement,
            activeHostAppsOnDevice: activeHostAppsOnDevice,
            maxActiveAppSlots: maxActiveAppSlots,
            portal: snapshot,
            pendingRequests: reservations,
            now: now
        )
        return AppIDBudgetEstimator.estimate(request)
    }

    /// Registers any missing App IDs for `plannedParts` through `AccountLedgerStore` so
    /// uncertain/dispatched failures are recorded as `.unknown` and never retried automatically.
    @discardableResult
    public func ensureAppIDsRegistered(
        session: AccountSessionRef,
        team: String,
        plannedParts: [PlannedPart],
        flow: AccountLedgerStore.Flow = .install,
        attempt: UUID = UUID(),
        consent: AccountMutationConsent,
        at now: Date
    ) async throws -> [String] {
        try requireConsent(consent, expected: .registerAppID)
        try requireValidSession(session, at: now)

        var orderedUnique: [String] = []
        var seenLower = Set<String>()
        for part in plannedParts {
            let trimmed = part.installedIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw AccountError.wrongStep }
            let lower = trimmed.lowercased()
            if seenLower.insert(lower).inserted {
                orderedUnique.append(trimmed)
            }
        }
        guard !orderedUnique.isEmpty else { throw AccountError.wrongStep }

        try await ledger.beginPlan(flow, attempt: attempt, team: team, identifiers: orderedUnique)

        for (idx, identifier) in orderedUnique.enumerated() {
            let snapshot = try await portalClient.fetchPortalSnapshot(session: session, team: team, at: now)
            let remainingWanted = Array(orderedUnique.dropFirst(idx + 1))
            _ = try await ledger.register(
                identifier,
                for: flow,
                attempt: attempt,
                team: team,
                wanted: remainingWanted,
                at: now,
                portal: snapshot
            ) { id in
                try await portalClient.registerAppID(
                    session: session,
                    team: team,
                    identifier: id,
                    name: id,
                    consent: consent
                )
            }
        }
        try await ledger.keepPlan(of: flow, only: nil)
        return orderedUnique
    }

    // MARK: - Consent-Gated Certificate & Profile Flows

    public func createCertificate(
        session: AccountSessionRef,
        team: String,
        keyReference: String,
        consent: AccountMutationConsent,
        at now: Date = Date()
    ) async throws -> SigningIdentityRef {
        try requireConsent(consent, expected: .createCertificate)
        try requireValidSession(session, at: now)
        return try await portalClient.requestCertificate(
            session: session,
            team: team,
            keyReference: keyReference,
            consent: consent
        )
    }

    public func revokeCertificate(
        session: AccountSessionRef,
        team: String,
        serial: String,
        consent: AccountMutationConsent,
        at now: Date = Date()
    ) async throws {
        try requireConsent(consent, expected: .revokeCertificate)
        try requireValidSession(session, at: now)
        try await portalClient.revokeCertificate(
            session: session,
            team: team,
            serial: serial,
            consent: consent
        )
    }

    public func profile(
        session: AccountSessionRef,
        team: String,
        installedIdentifier: String,
        devices: [DeviceRecord.ID],
        consent: AccountMutationConsent
    ) async throws -> ProfileMetadata {
        try await profile(
            session: session,
            team: team,
            installedIdentifier: installedIdentifier,
            devices: devices,
            consent: consent,
            at: Date()
        )
    }

    public func profile(
        session: AccountSessionRef,
        team: String,
        installedIdentifier: String,
        devices: [DeviceRecord.ID],
        consent: AccountMutationConsent,
        at now: Date
    ) async throws -> ProfileMetadata {
        try requireConsent(consent, expected: .provisionProfile)
        try requireValidSession(session, at: now)
        return try await portalClient.fetchProfile(
            session: session,
            team: team,
            installedIdentifier: installedIdentifier,
            devices: devices,
            consent: consent
        )
    }
}

// MARK: - Offline Mock Portal Client

public actor MockAccountPortalClient: AccountPortalClient {
    public enum RegistrationFailureMode: Sendable {
        case none
        case notSent
        case uncertainTimeout
    }

    public var requiresTwoFactor = false
    public var expectedTwoFactorCode = "123456"
    public var teams: [TeamRecord]
    public var registeredAppIDsByTeam: [String: [String]]
    public var remainingAppIDsByTeam: [String: Int]
    public var certificatesByTeam: [String: [SigningIdentityRef]]
    public var nextRegistrationFailure: RegistrationFailureMode = .none
    public var snapshotOffsetSeconds: TimeInterval = 0

    private var pendingChallenges: [String: AccountRef] = [:]
    private var nextCertIndex = 1

    public init(
        teams: [TeamRecord] = [TeamRecord(id: "MOCKTEAM01", name: "Mock Personal Team", isFreeAccount: true)],
        registeredAppIDsByTeam: [String: [String]] = [:],
        remainingAppIDsByTeam: [String: Int] = ["MOCKTEAM01": 10],
        certificatesByTeam: [String: [SigningIdentityRef]] = [:]
    ) {
        self.teams = teams
        self.registeredAppIDsByTeam = registeredAppIDsByTeam
        self.remainingAppIDsByTeam = remainingAppIDsByTeam
        self.certificatesByTeam = certificatesByTeam
    }

    public func setRequiresTwoFactor(_ enabled: Bool, code: String = "123456") {
        requiresTwoFactor = enabled
        expectedTwoFactorCode = code
    }

    public func setNextRegistrationFailure(_ mode: RegistrationFailureMode) {
        nextRegistrationFailure = mode
    }

    public func advanceSnapshotClock(by seconds: TimeInterval) {
        snapshotOffsetSeconds += seconds
    }

    public func signIn(account: AccountRef, consent: AccountMutationConsent, at now: Date = Date()) async throws -> AccountSignInResult {
        guard consent.ownerConfirmed, consent.action == .signIn else {
            throw AccountError.consentRequired(.signIn)
        }
        if requiresTwoFactor {
            let challengeID = "2fa-\(UUID().uuidString)"
            pendingChallenges[challengeID] = account
            return .twoFactorRequired(challengeID: challengeID)
        }
        return .authenticated(AccountSessionRef(
            account: account,
            sessionID: "mock-session-\(UUID().uuidString)",
            issuedAt: now.addingTimeInterval(-10),
            expiresAt: now.addingTimeInterval(3600)
        ))
    }

    public func submitTwoFactor(challengeID: String, code: String, at now: Date = Date()) async throws -> AccountSessionRef {
        guard let account = pendingChallenges[challengeID] else {
            throw AccountError.wrongStep
        }
        guard code == expectedTwoFactorCode else {
            let diag = AccountDiagnostics.classify(
                AccountErrorInput(source: "portal", code: "incorrectverificationcode", transactionState: .notDispatched)
            )
            throw AccountError.portalRejected(diag)
        }
        pendingChallenges.removeValue(forKey: challengeID)
        return AccountSessionRef(
            account: account,
            sessionID: "mock-session-\(UUID().uuidString)",
            issuedAt: now.addingTimeInterval(-10),
            expiresAt: now.addingTimeInterval(3600)
        )
    }

    public func fetchTeams(session: AccountSessionRef) async throws -> [TeamRecord] {
        teams
    }

    public func fetchPortalSnapshot(session: AccountSessionRef, team: String, at now: Date) async throws -> PortalSnapshot {
        PortalSnapshot(
            team: team,
            takenAt: now.addingTimeInterval(snapshotOffsetSeconds),
            isComplete: true,
            identifiers: registeredAppIDsByTeam[team] ?? [],
            remaining: remainingAppIDsByTeam[team]
        )
    }

    public func listCertificates(session: AccountSessionRef, team: String) async throws -> [SigningIdentityRef] {
        certificatesByTeam[team] ?? []
    }

    public func requestCertificate(
        session: AccountSessionRef,
        team: String,
        keyReference: String,
        consent: AccountMutationConsent
    ) async throws -> SigningIdentityRef {
        guard consent.ownerConfirmed, consent.action == .createCertificate else {
            throw AccountError.consentRequired(.createCertificate)
        }
        let serial = String(format: "MOCKCERT%04d", nextCertIndex)
        nextCertIndex += 1
        let ref = SigningIdentityRef(
            team: team,
            certificateSerial: serial,
            expiresAt: Date().addingTimeInterval(7 * 86_400),
            keyReference: keyReference
        )
        var list = certificatesByTeam[team] ?? []
        list.append(ref)
        certificatesByTeam[team] = list
        return ref
    }

    public func revokeCertificate(
        session: AccountSessionRef,
        team: String,
        serial: String,
        consent: AccountMutationConsent
    ) async throws {
        guard consent.ownerConfirmed, consent.action == .revokeCertificate else {
            throw AccountError.consentRequired(.revokeCertificate)
        }
        var list = certificatesByTeam[team] ?? []
        guard let idx = list.firstIndex(where: { $0.certificateSerial == serial }) else {
            throw AccountError.notFound
        }
        list.remove(at: idx)
        certificatesByTeam[team] = list
    }

    public func registerAppID(
        session: AccountSessionRef,
        team: String,
        identifier: String,
        name: String,
        consent: AccountMutationConsent
    ) async throws {
        guard consent.ownerConfirmed, consent.action == .registerAppID else {
            throw AccountError.consentRequired(.registerAppID)
        }
        let mode = nextRegistrationFailure
        nextRegistrationFailure = .none
        switch mode {
        case .none:
            break
        case .notSent:
            throw AppIDRequestNotSent()
        case .uncertainTimeout:
            let diag = AccountDiagnostics.classify(
                AccountErrorInput(source: "portal", code: "timedout", transactionState: .dispatchedOrUncertain)
            )
            throw AccountError.portalRejected(diag)
        }

        var list = registeredAppIDsByTeam[team] ?? []
        if !list.contains(where: { $0.lowercased() == identifier.lowercased() }) {
            let remaining = remainingAppIDsByTeam[team] ?? 0
            guard remaining > 0 else { throw AccountError.notEnoughAppIDs }
            list.append(identifier)
            registeredAppIDsByTeam[team] = list
            remainingAppIDsByTeam[team] = remaining - 1
        }
    }

    public func fetchProfile(
        session: AccountSessionRef,
        team: String,
        installedIdentifier: String,
        devices: [DeviceRecord.ID],
        consent: AccountMutationConsent
    ) async throws -> ProfileMetadata {
        guard consent.ownerConfirmed, consent.action == .provisionProfile else {
            throw AccountError.consentRequired(.provisionProfile)
        }
        let serials = (certificatesByTeam[team] ?? []).map(\.certificateSerial)
        return ProfileMetadata(
            uuid: UUID().uuidString,
            team: team,
            applicationIdentifier: "\(team).\(installedIdentifier)",
            expiresAt: Date().addingTimeInterval(7 * 86_400),
            certificateSerials: serials,
            deviceCount: devices.count,
            entitlementKeys: ["application-identifier", "com.apple.developer.team-identifier"]
        )
    }
}
