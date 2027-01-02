// Continuum Next — AccountEngine: Silent-by-default provisioning preflight.
//
// Runs certificate selection, App ID budget estimation, missing App ID registration,
// and provisioning profile lookup behind the scenes. Only surfaces a decision to the
// user when an action genuinely requires owner input (no usable certificate, App ID
// quota/slot limit, unconfirmed registration, or ambiguous pending request).

import ContinuumCore
import Foundation

public enum AccountDecisionNeeded: Equatable, Sendable {
    case noUsableCertificate(existingCount: Int)
    case confirmAppIDRegistration(missingIDs: [String], remainingAfter: Int)
    case appIDQuotaBlocked(needed: Int, remaining: Int, optionalExtensions: [PlannedPart], potentialSavings: Int)
    case activeSlotLimitBlocked(neededSlots: Int, maxSlots: Int)
    case ambiguousPendingRequests(identifiers: [String])
    case portalUnavailable
}

public enum AccountProvisioningOutcome: Equatable, Sendable {
    case ready(identity: SigningIdentityRef, profilesByPath: [String: ProfileMetadata], registeredIDs: [String])
    case needsDecision(AccountDecisionNeeded)
}

public struct AccountProvisioningFlow: Sendable {
    private let engine: AccountEngine

    public init(engine: AccountEngine) {
        self.engine = engine
    }

    /// Evaluates certificate availability, App ID budget, and provisioning profiles.
    /// Avoids unnecessary certificate creation or revocation: selects an existing valid
    /// certificate (`expiresAt > now`) whenever present, and stops with `.needsDecision`
    /// if none is usable.
    public func prepareProvisioning(
        session: AccountSessionRef,
        team: String,
        report: PackageReport,
        plannedParts: [PlannedPart],
        devices: [DeviceRecord.ID],
        isReplacement: Bool = false,
        activeHostAppsOnDevice: Int = 0,
        maxActiveAppSlots: Int = AccountLimits.freeAccountActiveAppLimit,
        appIDConsent: AccountMutationConsent? = nil,
        profileConsent: AccountMutationConsent,
        flow: AccountLedgerStore.Flow = .install,
        at now: Date = Date()
    ) async throws -> AccountProvisioningOutcome {
        // 1. Check for an existing valid certificate first (never create/revoke unnecessarily).
        let certs = try await engine.certificates(session: session, team: team, at: now)
        let validCert = certs
            .filter { $0.expiresAt > now }
            .sorted { $0.expiresAt > $1.expiresAt }
            .first
        guard let identity = validCert else {
            return .needsDecision(.noUsableCertificate(existingCount: certs.count))
        }

        // 2. Run advisory App ID budget & unsettled-request check silently.
        let estimate = try await engine.estimateBudget(
            session: session,
            team: team,
            report: report,
            plannedParts: plannedParts,
            flow: flow,
            isReplacement: isReplacement,
            activeHostAppsOnDevice: activeHostAppsOnDevice,
            maxActiveAppSlots: maxActiveAppSlots,
            at: now
        )

        switch estimate.status {
        case .readyNoRegistrationsNeeded:
            break
        case .ready(_, _, let remainingAfter):
            if let appIDConsent, appIDConsent.ownerConfirmed, appIDConsent.action == .registerAppID {
                _ = try await engine.ensureAppIDsRegistered(
                    session: session,
                    team: team,
                    plannedParts: plannedParts,
                    flow: flow,
                    consent: appIDConsent,
                    at: now
                )
            } else if !estimate.missingIDsToRegister.isEmpty {
                return .needsDecision(.confirmAppIDRegistration(
                    missingIDs: estimate.missingIDsToRegister,
                    remainingAfter: remainingAfter
                ))
            }
        case .blockedInsufficientAppIDs(let needed, let remaining, let optional):
            return .needsDecision(.appIDQuotaBlocked(
                needed: needed,
                remaining: remaining,
                optionalExtensions: optional,
                potentialSavings: estimate.potentialAppIDSavingsIfOptionalOmitted
            ))
        case .blockedActiveAppSlotLimit(let neededSlots, let maxSlots):
            return .needsDecision(.activeSlotLimitBlocked(neededSlots: neededSlots, maxSlots: maxSlots))
        case .blockedAmbiguousRequests(let identifiers):
            return .needsDecision(.ambiguousPendingRequests(identifiers: identifiers))
        case .blockedPortalUnusable, .blockedCapacityUnknown, .blockedInvalidPlan:
            return .needsDecision(.portalUnavailable)
        }

        // 3. Fetch matching provisioning profiles for each planned part.
        var profilesByPath: [String: ProfileMetadata] = [:]
        for part in plannedParts {
            let profile = try await engine.profile(
                session: session,
                team: team,
                installedIdentifier: part.installedIdentifier,
                devices: devices,
                consent: profileConsent,
                at: now
            )
            profilesByPath[part.path] = profile
        }

        return .ready(
            identity: identity,
            profilesByPath: profilesByPath,
            registeredIDs: estimate.missingIDsToRegister
        )
    }

    /// Silent-by-default wireless/in-place renewal: reuses existing valid certificate and
    /// existing App IDs to fetch fresh `ProfileMetadata` without creating/revoking certs
    /// or registering new App IDs.
    public func prepareRenewal(
        session: AccountSessionRef,
        team: String,
        report: PackageReport,
        existingInstallation: Installation,
        plannedParts: [PlannedPart],
        activeHostAppsOnDevice: Int = 1,
        maxActiveAppSlots: Int = AccountLimits.freeAccountActiveAppLimit,
        appIDConsent: AccountMutationConsent? = nil,
        profileConsent: AccountMutationConsent,
        at now: Date = Date()
    ) async throws -> AccountProvisioningOutcome {
        try await prepareProvisioning(
            session: session,
            team: team,
            report: report,
            plannedParts: plannedParts,
            devices: [existingInstallation.device],
            isReplacement: true,
            activeHostAppsOnDevice: activeHostAppsOnDevice,
            maxActiveAppSlots: maxActiveAppSlots,
            appIDConsent: appIDConsent,
            profileConsent: profileConsent,
            flow: .renewal,
            at: now
        )
    }
}
