// Continuum Next — AccountEngine: Advisory App ID budget estimator.
// Adapted from `qualification/phase4_gemini/AppIDBudgetEstimator.swift` to operate
// generically on `ContinuumCore.PackageReport` and `[PlannedPart]`.
//
// IMPORTANT: Estimates are advisory only — never authorization to strip extensions
// or register App IDs without owner confirmation.

import ContinuumCore
import Foundation

public enum AccountLimits {
    public static let freeAccountActiveAppLimit = 3
    public static let freeAccountAppIDWindowDays = 7
    public static let freeAccountAppIDWindowLimit = 10
}

public struct AppIDBudgetRequest: Sendable {
    public let team: String
    public let report: PackageReport
    public let plannedParts: [PlannedPart]
    public let isReplacement: Bool
    public let activeHostAppsOnDevice: Int
    public let maxActiveAppSlots: Int
    public let portal: PortalSnapshot
    public let pendingRequests: [AppIDRequest]
    public let now: Date

    public init(
        team: String,
        report: PackageReport,
        plannedParts: [PlannedPart],
        isReplacement: Bool = false,
        activeHostAppsOnDevice: Int = 0,
        maxActiveAppSlots: Int = AccountLimits.freeAccountActiveAppLimit,
        portal: PortalSnapshot,
        pendingRequests: [AppIDRequest] = [],
        now: Date
    ) {
        self.team = team
        self.report = report
        self.plannedParts = plannedParts
        self.isReplacement = isReplacement
        self.activeHostAppsOnDevice = activeHostAppsOnDevice
        self.maxActiveAppSlots = maxActiveAppSlots
        self.portal = portal
        self.pendingRequests = pendingRequests
        self.now = now
    }
}

public enum AppIDBudgetStatus: Equatable, Sendable {
    case ready(newRegistrations: Int, reservedTotal: Int, remainingAfter: Int)
    case readyNoRegistrationsNeeded
    case blockedActiveAppSlotLimit(neededSlots: Int, maxSlots: Int)
    case blockedInvalidPlan(reasons: [String])
    case blockedPortalUnusable
    case blockedAmbiguousRequests(identifiers: [String])
    case blockedCapacityUnknown
    case blockedInsufficientAppIDs(needed: Int, remaining: Int, optionalExtensions: [PlannedPart])
}

public struct AppIDBudgetEstimate: Equatable, Sendable {
    public let status: AppIDBudgetStatus
    public let activeAppSlotsUsed: Int
    public let activeAppSlotsNeeded: Int
    public let totalDistinctIDs: Int
    public let alreadyRegisteredIDs: [String]
    public let missingIDsToRegister: [String]
    public let unrelatedPendingReservedIDs: [String]
    public let totalReservedIDs: Int
    public let pendingUnknownIDs: [String]
    public let pendingNotSentIDs: [String]
    public let optionalExtensionsPresent: [PlannedPart]
    public let optionalMissingIDs: [String]
    public let optionalFreeableIDs: [String]
    public let potentialAppIDSavingsIfOptionalOmitted: Int
}

public enum AppIDBudgetEstimator {
    public static func estimate(_ req: AppIDBudgetRequest) -> AppIDBudgetEstimate {
        let slotsNeeded: Int
        let slotOverflow: Bool
        if !req.isReplacement {
            if req.activeHostAppsOnDevice < 0 {
                slotsNeeded = 0
                slotOverflow = true
            } else {
                let added = req.activeHostAppsOnDevice.addingReportingOverflow(1)
                slotsNeeded = added.overflow ? Int.max : added.partialValue
                slotOverflow = added.overflow
            }
        } else {
            slotsNeeded = max(req.activeHostAppsOnDevice, 1)
            slotOverflow = req.activeHostAppsOnDevice < 0
        }

        let partByPath = Dictionary(uniqueKeysWithValues: req.report.parts.map { ($0.path, $0) })
        let optionalPresent = req.plannedParts.filter { part in
            partByPath[part.path]?.kind == .appExtension
        }

        guard !req.team.isEmpty, !req.plannedParts.isEmpty else {
            return makeEstimate(
                status: .blockedInvalidPlan(reasons: ["Team or planned parts list is empty."]),
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: 0,
                registered: [], missing: [], unrelatedReserved: [], reservedTotal: 0,
                unknown: [], notSent: [], optionalPresent: optionalPresent,
                optionalMissing: [], optionalFreeable: []
            )
        }

        // Deduplicate installed identifiers case-insensitively while preserving sorted display order.
        var canonicalByLower: [String: String] = [:]
        for part in req.plannedParts {
            let trimmed = part.installedIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return makeEstimate(
                    status: .blockedInvalidPlan(reasons: ["Planned part has an empty installed identifier."]),
                    req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: 0,
                    registered: [], missing: [], unrelatedReserved: [], reservedTotal: 0,
                    unknown: [], notSent: [], optionalPresent: optionalPresent,
                    optionalMissing: [], optionalFreeable: []
                )
            }
            let lower = trimmed.lowercased()
            if canonicalByLower[lower] == nil {
                canonicalByLower[lower] = trimmed
            }
        }
        let distinctIDs = canonicalByLower.values.sorted { $0.lowercased() < $1.lowercased() }

        let registered = distinctIDs.filter { req.portal.contains($0) }
        let missing = distinctIDs.filter { !req.portal.contains($0) }
        let missingLower = Set(missing.map { $0.lowercased() })

        let teamPending = req.pendingRequests.filter { $0.team == req.team }
        let pendingUnknown = teamPending.filter { $0.state == .unknown }.map(\.identifier).sorted()
        let pendingNotSent = teamPending.filter { $0.state == .notSent }.map(\.identifier).sorted()

        // Any unsettled pending request that is absent from the portal reserves a slot.
        let allUnsettledAbsentLower = Set(
            teamPending
                .filter { !req.portal.contains($0.identifier) }
                .map { $0.identifier.lowercased() }
        )
        let unrelatedReserved = teamPending
            .filter { !req.portal.contains($0.identifier) && !missingLower.contains($0.identifier.lowercased()) }
            .map(\.identifier)
            .sorted()

        let reservedLower = missingLower.union(allUnsettledAbsentLower)
        let reservedTotal = reservedLower.count

        let optionalLower = Set(optionalPresent.map { $0.installedIdentifier.lowercased() })
        let optionalMissing = missing.filter { optionalLower.contains($0.lowercased()) }
        let optionalFreeable = optionalMissing.filter { !allUnsettledAbsentLower.contains($0.lowercased()) }

        let status: AppIDBudgetStatus
        if slotOverflow || slotsNeeded > req.maxActiveAppSlots {
            status = .blockedActiveAppSlotLimit(neededSlots: slotsNeeded, maxSlots: req.maxActiveAppSlots)
        } else if !req.portal.isCurrent(req.team, at: req.now) {
            status = .blockedPortalUnusable
        } else {
            let conflictingUnknown = pendingUnknown.filter { id in
                distinctIDs.contains { $0.lowercased() == id.lowercased() }
            }
            if !conflictingUnknown.isEmpty {
                status = .blockedAmbiguousRequests(identifiers: conflictingUnknown)
            } else if reservedTotal == 0 {
                status = .readyNoRegistrationsNeeded
            } else if let remaining = req.portal.remaining {
                if reservedTotal <= remaining {
                    status = .ready(
                        newRegistrations: missing.count,
                        reservedTotal: reservedTotal,
                        remainingAfter: remaining - reservedTotal
                    )
                } else {
                    status = .blockedInsufficientAppIDs(
                        needed: reservedTotal,
                        remaining: remaining,
                        optionalExtensions: optionalPresent
                    )
                }
            } else {
                status = .blockedCapacityUnknown
            }
        }

        return makeEstimate(
            status: status,
            req: req,
            slotsNeeded: slotsNeeded,
            totalDistinctIDs: distinctIDs.count,
            registered: registered,
            missing: missing,
            unrelatedReserved: unrelatedReserved,
            reservedTotal: reservedTotal,
            unknown: pendingUnknown,
            notSent: pendingNotSent,
            optionalPresent: optionalPresent,
            optionalMissing: optionalMissing,
            optionalFreeable: optionalFreeable
        )
    }

    private static func makeEstimate(
        status: AppIDBudgetStatus,
        req: AppIDBudgetRequest,
        slotsNeeded: Int,
        totalDistinctIDs: Int,
        registered: [String],
        missing: [String],
        unrelatedReserved: [String],
        reservedTotal: Int,
        unknown: [String],
        notSent: [String],
        optionalPresent: [PlannedPart],
        optionalMissing: [String],
        optionalFreeable: [String]
    ) -> AppIDBudgetEstimate {
        AppIDBudgetEstimate(
            status: status,
            activeAppSlotsUsed: req.activeHostAppsOnDevice,
            activeAppSlotsNeeded: slotsNeeded,
            totalDistinctIDs: totalDistinctIDs,
            alreadyRegisteredIDs: registered,
            missingIDsToRegister: missing,
            unrelatedPendingReservedIDs: unrelatedReserved,
            totalReservedIDs: reservedTotal,
            pendingUnknownIDs: unknown,
            pendingNotSentIDs: notSent,
            optionalExtensionsPresent: optionalPresent,
            optionalMissingIDs: optionalMissing,
            optionalFreeableIDs: optionalFreeable,
            potentialAppIDSavingsIfOptionalOmitted: optionalFreeable.count
        )
    }
}
