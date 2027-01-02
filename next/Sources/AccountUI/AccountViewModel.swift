// Continuum Next — AccountUI: Observable view-model for iOS 16+ and macOS 13+ hosts.
// Depends only on `AccountEngine` and `ContinuumCore`. Never stores passwords or private keys.

import AccountEngine
import ContinuumCore
import Foundation
import SwiftUI

@MainActor
public final class AccountViewModel: ObservableObject {
    @Published public private(set) var session: AccountSessionRef?
    @Published public private(set) var pendingTwoFactorChallengeID: String?
    @Published public private(set) var teams: [TeamRecord] = []
    @Published public var selectedTeamID: String?
    @Published public private(set) var snapshot: PortalSnapshot?
    @Published public private(set) var certificates: [SigningIdentityRef] = []
    @Published public private(set) var openRequests: [AppIDRequest] = []
    @Published public private(set) var isBusy = false
    @Published public var pendingDecision: AccountDecisionNeeded?
    @Published public var diagnostic: AccountDiagnostic?
    @Published public var noticeMessage: String?

    public let engine: AccountEngine

    public init(engine: AccountEngine) {
        self.engine = engine
    }

    public func setPendingDecision(_ decision: AccountDecisionNeeded?) {
        pendingDecision = decision
    }

    public static func decisionSummary(for decision: AccountDecisionNeeded) -> String {
        switch decision {
        case .noUsableCertificate(let count):
            return count == 0
                ? "No signing certificate was found on this team. Transfer one from your Mac or request a new certificate."
                : "Your existing signing certificate has expired. Transfer a valid certificate from your Mac or request a new one."
        case .confirmAppIDRegistration(let missingIDs, let remainingAfter):
            return "Register \(missingIDs.count) new App ID(s) (\(remainingAfter) remaining in your 7-day window)?"
        case .appIDQuotaBlocked(let needed, let remaining, _, let savings):
            if savings > 0 {
                return "Needs \(needed) App ID(s) but only \(remaining) remain. Omitting optional extensions can save \(savings)."
            }
            return "Needs \(needed) App ID(s) but only \(remaining) remain in the 7-day window."
        case .activeSlotLimitBlocked(let neededSlots, let maxSlots):
            return "Free accounts allow \(maxSlots) active sideloaded apps (\(neededSlots) needed)."
        case .ambiguousPendingRequests(let identifiers):
            return "Waiting on unconfirmed App ID request(s): \(identifiers.joined(separator: ", ")). Refresh before retrying."
        case .portalUnavailable:
            return "Apple Developer Portal capacity could not be verified. Refresh and try again."
        }
    }

    public var selectedTeam: TeamRecord? {
        teams.first { $0.id == selectedTeamID } ?? teams.first
    }

    public func refreshLedger() async {
        do {
            openRequests = try await engine.ledger.openRequests()
        } catch {
            applyError(error)
        }
    }

    public func signIn(account: AccountRef, consent: AccountMutationConsent) async {
        isBusy = true
        defer { isBusy = false }
        diagnostic = nil
        noticeMessage = nil

        do {
            let result = try await engine.signIn(account: account, consent: consent)
            switch result {
            case .authenticated(let newSession):
                session = newSession
                pendingTwoFactorChallengeID = nil
                await refreshAccountState()
            case .twoFactorRequired(let challengeID):
                pendingTwoFactorChallengeID = challengeID
            }
        } catch {
            applyError(error)
        }
    }

    public func submitTwoFactor(code: String) async {
        guard let challengeID = pendingTwoFactorChallengeID else {
            noticeMessage = "No two-factor challenge is active."
            return
        }
        isBusy = true
        defer { isBusy = false }
        diagnostic = nil
        noticeMessage = nil

        do {
            session = try await engine.submitTwoFactor(challengeID: challengeID, code: code)
            pendingTwoFactorChallengeID = nil
            await refreshAccountState()
        } catch {
            applyError(error)
        }
    }

    public func refreshAccountState(at now: Date = Date()) async {
        await refreshLedger()
        guard let session else { return }
        isBusy = true
        defer { isBusy = false }

        do {
            let loadedTeams = try await engine.teams(session: session)
            teams = loadedTeams
            if selectedTeamID == nil || !loadedTeams.contains(where: { $0.id == selectedTeamID }) {
                selectedTeamID = loadedTeams.first?.id
            }
            if let teamID = selectedTeam?.id {
                snapshot = try await engine.portalSnapshot(session: session, team: teamID, at: now)
                certificates = try await engine.certificates(session: session, team: teamID)
            } else {
                snapshot = nil
                certificates = []
            }
        } catch {
            applyError(error)
        }
    }

    public func createCertificate(keyReference: String, consent: AccountMutationConsent) async {
        guard let session, let teamID = selectedTeam?.id else {
            noticeMessage = "Sign in and select a team first."
            return
        }
        isBusy = true
        defer { isBusy = false }
        diagnostic = nil
        noticeMessage = nil

        do {
            _ = try await engine.createCertificate(
                session: session,
                team: teamID,
                keyReference: keyReference,
                consent: consent
            )
            certificates = try await engine.certificates(session: session, team: teamID)
        } catch {
            applyError(error)
        }
    }

    public func revokeCertificate(serial: String, consent: AccountMutationConsent) async {
        guard let session, let teamID = selectedTeam?.id else {
            noticeMessage = "Sign in and select a team first."
            return
        }
        isBusy = true
        defer { isBusy = false }
        diagnostic = nil
        noticeMessage = nil

        do {
            try await engine.revokeCertificate(
                session: session,
                team: teamID,
                serial: serial,
                consent: consent
            )
            certificates = try await engine.certificates(session: session, team: teamID)
        } catch {
            applyError(error)
        }
    }

    public func restoreSession(account: AccountRef) async {
        isBusy = true
        defer { isBusy = false }
        diagnostic = nil
        noticeMessage = nil

        do {
            if let restored = try await engine.restoreSession(account: account) {
                session = restored
                pendingTwoFactorChallengeID = nil
                await refreshAccountState()
            }
        } catch {
            applyError(error)
        }
    }

    public func signOut() {
        let existing = session
        clearLocalState()
        if let existing {
            Task { await engine.signOut(existing) }
        }
    }

    public func signOutAndWait() async {
        let existing = session
        clearLocalState()
        if let existing {
            await engine.signOut(existing)
        }
    }

    private func clearLocalState() {
        session = nil
        pendingTwoFactorChallengeID = nil
        teams = []
        selectedTeamID = nil
        snapshot = nil
        certificates = []
        diagnostic = nil
        noticeMessage = nil
    }

    private func applyError(_ error: Error) {
        if let accountError = error as? AccountError {
            switch accountError {
            case .consentRequired(let action):
                noticeMessage = "Owner confirmation is required before \(action.rawValue)."
            case .signInBlockedUntilReviewed:
                noticeMessage = "Sign-in is blocked after an earlier failure or unfinished attempt. Review account status before trying again."
            case .sessionExpired:
                session = nil
                noticeMessage = "Your session expired. Sign in again to refresh."
            case .twoFactorRequired:
                noticeMessage = "Two-factor verification is required."
            case .ambiguousRequest(let identifier):
                diagnostic = AccountDiagnostics.classify(
                    AccountErrorInput(source: "accountledger", code: "unansweredappidrequest", transactionState: .dispatchedOrUncertain)
                )
                noticeMessage = "Pending request for \(identifier) is unconfirmed."
            case .portalUnusable:
                noticeMessage = "The portal App ID snapshot is incomplete or stale. Refresh before continuing."
            case .notEnoughAppIDs:
                diagnostic = AccountDiagnostics.classify(
                    AccountErrorInput(source: "accountledger", code: "notenoughappids", transactionState: .notDispatched)
                )
            case .wrongStep:
                noticeMessage = "This account step cannot run in the current state."
            case .unreadable, .tooLarge:
                noticeMessage = "The local account ledger could not be read."
            case .notFound:
                noticeMessage = "The requested certificate or record was not found."
            case .portalRejected(let diag):
                diagnostic = diag
            }
        } else {
            diagnostic = AccountDiagnostics.classify(
                AccountErrorInput(source: "unknown", code: nil, transactionState: .notDispatched)
            )
        }
    }
}
