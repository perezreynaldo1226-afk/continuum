import Foundation

// Pure offline extension/entitlement inventory and advisory App ID budget estimator for Phase 4.
// Reuses UpdateRole, UpdateVariant, InstalledBundle, CopyIdentity, PortalSnapshot,
// UpdateJournal.Request, and isUpdateIdentifier from Claude's Phase 4 contracts.
//
// IMPORTANT: Estimates are advisory only, never an authorization. Adding/removing extensions
// and registering App IDs must still flow through UpdatePlan confirmations and
// UpdateJournal.register. Nothing here strips extensions, changes signing policy,
// registers IDs, or contacts Apple.

struct ExtensionDescriptor: Equatable, Codable {
    let role: UpdateRole
    let bundleName: String
    let packagedPath: String
    let isEssential: Bool
    let extensionPoints: [String]
    let entitlementKeys: [String]
    /// Distinct-profile prediction when this bundle does not reuse the host profile.
    let appIDCost: Int
    let featureSacrificedIfOmitted: String
    let notes: String
}

enum ExtensionInventory {
    static let freeAccountActiveAppLimit = 3
    static let freeAccountAppIDWindowDays = 7
    static let freeAccountAppIDWindowLimit = 10

    /// Exact inventory verified against pinned LiveContainer (9f1b58f4) and SideStore (6c257acf).
    /// Total of 5 App IDs is the distinct-profile prediction when host and all 4 extensions
    /// carry separate App IDs (not a universal initial cost; host-profile reuse may reduce it).
    /// Note: SideStoreApp.framework is dylibified in-process by LiveContainer/.github/build_github.sh
    /// and consumes 0 extra App IDs and 0 extra active app slots.
    static let continuumCombined: [ExtensionDescriptor] = [
        ExtensionDescriptor(
            role: .host,
            bundleName: "LiveContainer.app",
            packagedPath: "Payload/LiveContainer.app",
            isEssential: true,
            extensionPoints: [],
            entitlementKeys: [
                "application-identifier",
                "com.apple.developer.team-identifier",
                "com.apple.security.application-groups",
                "keychain-access-groups",
                "get-task-allow",
                "com.apple.developer.kernel.increased-memory-limit",
                "com.apple.developer.healthkit",
                "com.apple.developer.healthkit.access",
                "com.apple.developer.healthkit.background-delivery",
            ],
            appIDCost: 1,
            featureSacrificedIfOmitted: "Required host application; cannot be omitted.",
            notes: "Embeds SideStoreApp.framework as an in-process dylib (0 additional App IDs / active slots)."
        ),
        ExtensionDescriptor(
            role: .liveProcess,
            bundleName: "LiveProcess.appex",
            packagedPath: "Payload/LiveContainer.app/PlugIns/LiveProcess.appex",
            isEssential: true,
            extensionPoints: ["com.apple.ar.viewer"],
            entitlementKeys: [
                "com.apple.security.application-groups",
                "keychain-access-groups",
                "get-task-allow",
                "com.apple.developer.kernel.increased-memory-limit",
                "com.apple.developer.healthkit",
                "com.apple.developer.healthkit.access",
                "com.apple.developer.healthkit.background-delivery",
            ],
            appIDCost: 1,
            featureSacrificedIfOmitted: "Disables multitasking, warm guest sessions (up to 3), and isolated guest processes.",
            notes: "Declares audio and bluetooth-central UIBackgroundModes; required for UpdatePlan (.removesLiveProcess is refused)."
        ),
        ExtensionDescriptor(
            role: .launchApp,
            bundleName: "LaunchAppExtension.appex",
            packagedPath: "Payload/LiveContainer.app/Extensions/LaunchAppExtension.appex",
            isEssential: false,
            extensionPoints: ["com.apple.appintents-extension", "com.apple.share-services"],
            entitlementKeys: ["com.apple.security.application-groups"],
            appIDCost: 1,
            featureSacrificedIfOmitted: "Removes quick-launch App Intents / Shortcuts extension and its share-services entry.",
            notes: "ExtensionKit extension (explicitFileType = wrapper.extensionkit-extension); optional advisory savings: 1 App ID if distinct profile."
        ),
        ExtensionDescriptor(
            role: .share,
            bundleName: "ShareExtension.appex",
            packagedPath: "Payload/LiveContainer.app/PlugIns/ShareExtension.appex",
            isEssential: false,
            extensionPoints: ["com.apple.share-services"],
            entitlementKeys: ["com.apple.security.application-groups"],
            appIDCost: 1,
            featureSacrificedIfOmitted: "Removes system Share Sheet import of IPAs, tweaks, and links into LiveContainer.",
            notes: "Users can still import files via in-app pickers and Repos; optional advisory savings: 1 App ID if distinct profile."
        ),
        ExtensionDescriptor(
            role: .widget,
            bundleName: "LiveWidgetExtension.appex",
            packagedPath: "Payload/LiveContainer.app/PlugIns/LiveWidgetExtension.appex",
            isEssential: false,
            extensionPoints: ["com.apple.widgetkit-extension"],
            entitlementKeys: [
                "application-identifier",
                "com.apple.developer.team-identifier",
                "com.apple.security.application-groups",
                "get-task-allow",
            ],
            appIDCost: 1,
            featureSacrificedIfOmitted: "Removes home-screen expiration and refresh WidgetKit widgets.",
            notes: "Repackaged from SideStore's standalone AltWidgetExtension.appex by build_github.sh:64-67 (renamed to *.LiveWidget); NOT registered separately inside SideStoreApp.framework."
        ),
    ]

    /// Reference entry for standalone SideStore (6c257acf) when NOT embedded in LiveContainer.
    static let standaloneSideStoreWidget = ExtensionDescriptor(
        role: .widget,
        bundleName: "AltWidgetExtension.appex",
        packagedPath: "Payload/SideStore.app/PlugIns/AltWidgetExtension.appex",
        isEssential: false,
        extensionPoints: ["com.apple.widgetkit-extension"],
        entitlementKeys: ["com.apple.security.application-groups"],
        appIDCost: 1,
        featureSacrificedIfOmitted: "Removes home-screen expiration widgets in standalone SideStore.",
        notes: "Separate from LiveWidgetExtension.appex only in standalone SideStore builds; combined builds move and rename it."
    )

    static let secondaryCopyBundles: [ExtensionDescriptor] = [continuumCombined[0]]

    static func descriptor(for role: UpdateRole) -> ExtensionDescriptor {
        continuumCombined.first { $0.role == role }!
    }

    static func optionalExtensions(in roles: [UpdateRole]) -> [ExtensionDescriptor] {
        let roleSet = Set(roles)
        return continuumCombined.filter { roleSet.contains($0.role) && !$0.isEssential }
    }
}

struct AppIDBudgetRequest {
    let variant: UpdateVariant
    let target: CopyIdentity
    /// Existing installed copy for in-place updates; nil for a brand-new install estimate.
    let previous: CopyIdentity?
    let otherCopyIdentifiers: Set<String>
    let activeHostAppsOnDevice: Int
    let maxActiveAppSlots: Int
    let portal: PortalSnapshot
    let pendingRequests: [UpdateJournal.Request]
    let now: Date

    init(
        variant: UpdateVariant,
        target: CopyIdentity,
        previous: CopyIdentity? = nil,
        otherCopyIdentifiers: Set<String> = [],
        activeHostAppsOnDevice: Int = 0,
        maxActiveAppSlots: Int = ExtensionInventory.freeAccountActiveAppLimit,
        portal: PortalSnapshot,
        pendingRequests: [UpdateJournal.Request] = [],
        now: Date
    ) {
        self.variant = variant
        self.target = target
        self.previous = previous
        self.otherCopyIdentifiers = otherCopyIdentifiers
        self.activeHostAppsOnDevice = activeHostAppsOnDevice
        self.maxActiveAppSlots = maxActiveAppSlots
        self.portal = portal
        self.pendingRequests = pendingRequests
        self.now = now
    }
}

enum AppIDBudgetStatus: Equatable {
    case ready(newRegistrations: Int, reservedTotal: Int, remainingAfter: Int)
    case readyNoRegistrationsNeeded
    case blockedActiveAppSlotLimit(neededSlots: Int, maxSlots: Int)
    case blockedIdentityMismatch(reasons: [String])
    case blockedPortalUnusable
    case blockedAmbiguousRequests(identifiers: [String])
    case blockedCapacityUnknown
    case blockedInsufficientAppIDs(needed: Int, remaining: Int, optionalExtensions: [ExtensionDescriptor])
}

struct AppIDBudgetEstimate: Equatable {
    /// Advisory estimate only; never authorizes registration or extension removal.
    let status: AppIDBudgetStatus
    /// Host app slots are separate from App ID registrations (extensions consume 0 active app slots).
    let activeAppSlotsUsed: Int
    let activeAppSlotsNeeded: Int
    let totalDistinctIDs: Int
    let alreadyRegisteredIDs: [String]
    let missingIDsToRegister: [String]
    /// Unsettled same-team pending IDs outside the target that are absent from the portal
    /// and still reserve capacity (matching UpdateJournal.register).
    let unrelatedPendingReservedIDs: [String]
    /// Deduplicated count of missing target IDs + unrelated absent same-team pending IDs.
    let totalReservedIDs: Int
    let pendingUnknownIDs: [String]
    let pendingNotSentIDs: [String]
    /// Advisory only — never automatically stripped.
    let optionalExtensionsPresent: [ExtensionDescriptor]
    /// Missing optional target IDs (distinct future registration count if omitted).
    let optionalMissingIDs: [String]
    /// Missing optional target IDs NOT already reserved by an unsettled same-team pending request.
    let optionalFreeableIDs: [String]
    /// Capacity freed right now by omitting optional extensions (exact reservation-set delta:
    /// omits any ID already held by an unsettled .unknown or .notSent pending request).
    let potentialAppIDSavingsIfOptionalOmitted: Int
}

enum AppIDBudgetEstimator {
    static func estimate(_ req: AppIDBudgetRequest) -> AppIDBudgetEstimate {
        let bundles = req.target.bundles.sorted { $0.role < $1.role }
        let distinctRoles = Set(bundles.map(\.role))
        let optionalPresent = ExtensionInventory.optionalExtensions(in: bundles.map(\.role))

        // Overflow-proof slot calculation (never traps on Int.max or negative counts).
        let slotsNeeded: Int
        let slotOverflow: Bool
        if req.previous == nil {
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

        // Validate target and prior identities before building role dictionaries or counting.
        var identityErrors: [String] = []
        guard let host = bundles.first(where: { $0.role == .host }), !host.usesHostProfile,
              !req.target.team.isEmpty, distinctRoles.count == bundles.count else {
            return makeEstimate(
                status: .blockedIdentityMismatch(reasons: ["Target identity is incomplete or contains duplicate roles."]),
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: 0,
                registered: [], missing: [], unrelatedReserved: [], reservedTotal: 0,
                unknown: [], notSent: [], optionalPresent: optionalPresent, optionalMissing: [], optionalFreeable: []
            )
        }
        if req.variant == .secondary && bundles.count != 1 {
            identityErrors.append("Secondary LiveContainer copies carry only the host bundle (no extensions or store).")
        }
        if req.variant == .primary && !distinctRoles.contains(.liveProcess) {
            identityErrors.append("Primary Continuum requires LiveProcess.appex for warm guest isolation.")
        }

        var seenNames = Set<String>()
        let otherLower = Set(req.otherCopyIdentifiers.map { $0.lowercased() })
        for bundle in bundles {
            let lower = bundle.identifier.lowercased()
            if !isUpdateIdentifier(bundle.identifier) {
                identityErrors.append("Invalid bundle identifier: \(bundle.identifier)")
            }
            if !seenNames.insert(lower).inserted || otherLower.contains(lower) {
                identityErrors.append("Identifier collides with another bundle or installed copy: \(bundle.identifier)")
            }
        }

        if let prev = req.previous {
            var prevByRole: [UpdateRole: InstalledBundle] = [:]
            var prevSeenNames = Set<String>()
            var prevValid = true
            for bundle in prev.bundles {
                if prevByRole.updateValue(bundle, forKey: bundle.role) != nil {
                    identityErrors.append("Installed copy contains duplicate role: \(bundle.role.rawValue).")
                    prevValid = false
                }
                if !prevSeenNames.insert(bundle.identifier.lowercased()).inserted {
                    identityErrors.append("Installed copy contains duplicate identifier: \(bundle.identifier).")
                    prevValid = false
                }
                if !isUpdateIdentifier(bundle.identifier) {
                    identityErrors.append("Installed copy contains invalid identifier: \(bundle.identifier).")
                    prevValid = false
                }
            }
            if prev.team.isEmpty || prevByRole[.host] == nil || prevByRole[.host]?.usesHostProfile == true {
                identityErrors.append("Installed copy identity is incomplete.")
                prevValid = false
            }
            if prevValid {
                if prev.team != req.target.team {
                    identityErrors.append("Team mismatch between installed copy (\(prev.team)) and target (\(req.target.team)).")
                }
                if prev.hostIdentifier?.lowercased() != host.identifier.lowercased() {
                    identityErrors.append("Host bundle identifier mismatch.")
                }
                for bundle in bundles {
                    if let existing = prevByRole[bundle.role] {
                        if existing.identifier.lowercased() != bundle.identifier.lowercased() {
                            identityErrors.append("Extension identifier mismatch for \(bundle.role.rawValue).")
                        }
                        if existing.appGroups != bundle.appGroups {
                            identityErrors.append("App Group policy changed for \(bundle.role.rawValue).")
                        }
                        if existing.usesHostProfile != bundle.usesHostProfile {
                            identityErrors.append("Profile policy changed for \(bundle.role.rawValue).")
                        }
                    }
                }
                if prevByRole[.liveProcess] != nil && !distinctRoles.contains(.liveProcess) {
                    identityErrors.append("Cannot remove LiveProcess.appex from an existing installation.")
                }
            }
        }

        let standaloneBundles = bundles.filter { !$0.usesHostProfile }
        let totalDistinct = Set(standaloneBundles.map { $0.identifier.lowercased() }).count
        if !identityErrors.isEmpty {
            return makeEstimate(
                status: .blockedIdentityMismatch(reasons: identityErrors),
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
                registered: [], missing: [], unrelatedReserved: [], reservedTotal: 0,
                unknown: [], notSent: [], optionalPresent: optionalPresent, optionalMissing: [], optionalFreeable: []
            )
        }

        if slotOverflow || req.activeHostAppsOnDevice < 0 || req.maxActiveAppSlots < 0 || slotsNeeded > req.maxActiveAppSlots {
            return makeEstimate(
                status: .blockedActiveAppSlotLimit(neededSlots: max(slotsNeeded, 0), maxSlots: max(req.maxActiveAppSlots, 0)),
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
                registered: [], missing: [], unrelatedReserved: [], reservedTotal: 0,
                unknown: [], notSent: [], optionalPresent: optionalPresent, optionalMissing: [], optionalFreeable: []
            )
        }

        // Reuse PortalSnapshot.isCurrent(_:at:) from UpdatePlan.swift.
        guard req.portal.isCurrent(req.target.team, at: req.now) else {
            return makeEstimate(
                status: .blockedPortalUnusable,
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
                registered: [], missing: [], unrelatedReserved: [], reservedTotal: 0,
                unknown: [], notSent: [], optionalPresent: optionalPresent, optionalMissing: [], optionalFreeable: []
            )
        }

        // Match #23 UpdateJournal.register / checkRegistrations strictly-newer evidence rule:
        // a portal snapshot predating or equal to askedAt / checkedAt can never prove an
        // open request is settled or safe to register.
        let sameTeamPending = req.pendingRequests.filter { $0.team == req.target.team }
        for request in sameTeamPending {
            let newestRequired = max(request.askedAt, request.checkedAt ?? request.askedAt)
            if !(req.portal.takenAt > newestRequired) {
                return makeEstimate(
                    status: .blockedPortalUnusable,
                    req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
                    registered: [], missing: [], unrelatedReserved: [], reservedTotal: 0,
                    unknown: [], notSent: [], optionalPresent: optionalPresent, optionalMissing: [], optionalFreeable: []
                )
            }
        }

        // Reconcile against #23 UpdateJournal.Request entries for the same team.
        // Any absent same-team pending request reserves an App ID slot (deduplicated
        // case-insensitively with missing target IDs), matching UpdateJournal.register.
        let absentPendingRequests = sameTeamPending.filter { !req.portal.contains($0.identifier) }
        let absentPendingLower = Set(absentPendingRequests.map { $0.identifier.lowercased() })

        var registered: [String] = []
        var missing: [String] = []
        var optionalMissing: [String] = []
        var optionalFreeable: [String] = []
        var optionalFreeableBundles: [InstalledBundle] = []
        let optionalRoles = Set(optionalPresent.map(\.role))

        for bundle in standaloneBundles {
            if req.portal.contains(bundle.identifier) {
                registered.append(bundle.identifier)
            } else {
                missing.append(bundle.identifier)
                if optionalRoles.contains(bundle.role) {
                    optionalMissing.append(bundle.identifier)
                    // Only an ID NOT already held by an unsettled same-team pending request
                    // leaves the reservation set if omitted right now; otherwise omitting it
                    // merely moves it into unrelatedPendingReservedIDs and frees 0 capacity.
                    if !absentPendingLower.contains(bundle.identifier.lowercased()) {
                        optionalFreeable.append(bundle.identifier)
                        optionalFreeableBundles.append(bundle)
                    }
                }
            }
        }

        let relevantMissingLower = Set(missing.map { $0.lowercased() })
        var reservedLower = relevantMissingLower
        var unrelatedReserved: [String] = []
        var unknownIDs: [String] = []
        var notSentIDs: [String] = []
        for request in absentPendingRequests {
            let lower = request.identifier.lowercased()
            if !relevantMissingLower.contains(lower) && reservedLower.insert(lower).inserted {
                unrelatedReserved.append(request.identifier)
            }
            if relevantMissingLower.contains(lower) {
                switch request.state {
                case .unknown:
                    if !unknownIDs.contains(where: { $0.lowercased() == lower }) {
                        unknownIDs.append(request.identifier)
                    }
                case .notSent:
                    if !notSentIDs.contains(where: { $0.lowercased() == lower }) {
                        notSentIDs.append(request.identifier)
                    }
                }
            }
        }

        let reservedTotal = reservedLower.count

        if !unknownIDs.isEmpty {
            return makeEstimate(
                status: .blockedAmbiguousRequests(identifiers: unknownIDs),
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
                registered: registered, missing: missing, unrelatedReserved: unrelatedReserved,
                reservedTotal: reservedTotal, unknown: unknownIDs, notSent: notSentIDs,
                optionalPresent: optionalPresent, optionalMissing: optionalMissing,
                optionalFreeable: optionalFreeable
            )
        }

        if missing.isEmpty {
            return makeEstimate(
                status: .readyNoRegistrationsNeeded,
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
                registered: registered, missing: [], unrelatedReserved: unrelatedReserved,
                reservedTotal: reservedTotal, unknown: [], notSent: notSentIDs,
                optionalPresent: optionalPresent, optionalMissing: [],
                optionalFreeable: []
            )
        }

        guard let remaining = req.portal.remaining, remaining >= 0 else {
            return makeEstimate(
                status: .blockedCapacityUnknown,
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
                registered: registered, missing: missing, unrelatedReserved: unrelatedReserved,
                reservedTotal: reservedTotal, unknown: [], notSent: notSentIDs,
                optionalPresent: optionalPresent, optionalMissing: optionalMissing,
                optionalFreeable: optionalFreeable
            )
        }

        if remaining < reservedTotal {
            let advisory = optionalFreeableBundles.map { ExtensionInventory.descriptor(for: $0.role) }
            return makeEstimate(
                status: .blockedInsufficientAppIDs(needed: reservedTotal, remaining: remaining, optionalExtensions: advisory),
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
                registered: registered, missing: missing, unrelatedReserved: unrelatedReserved,
                reservedTotal: reservedTotal, unknown: [], notSent: notSentIDs,
                optionalPresent: optionalPresent, optionalMissing: optionalMissing,
                optionalFreeable: optionalFreeable
            )
        }

        return makeEstimate(
            status: .ready(newRegistrations: missing.count, reservedTotal: reservedTotal, remainingAfter: remaining - reservedTotal),
            req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
            registered: registered, missing: missing, unrelatedReserved: unrelatedReserved,
            reservedTotal: reservedTotal, unknown: [], notSent: notSentIDs,
            optionalPresent: optionalPresent, optionalMissing: optionalMissing,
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
        optionalPresent: [ExtensionDescriptor],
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
