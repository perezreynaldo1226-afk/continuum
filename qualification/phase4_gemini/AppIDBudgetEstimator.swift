import Foundation

// Pure offline extension/entitlement inventory and App ID budget estimator for Phase 4.
// Reuses UpdateRole, UpdateVariant, InstalledBundle, CopyIdentity, PortalSnapshot,
// UpdateJournal.Request, and isUpdateIdentifier from Claude's Phase 4 contracts.
// Nothing here strips extensions, changes signing policy, registers IDs, or contacts Apple.

struct ExtensionDescriptor: Equatable, Codable {
    let role: UpdateRole
    let bundleName: String
    let packagedPath: String
    let isEssential: Bool
    let extensionPoints: [String]
    let entitlementKeys: [String]
    let appIDCost: Int
    let featureSacrificedIfOmitted: String
    let notes: String
}

enum ExtensionInventory {
    static let freeAccountActiveAppLimit = 3
    static let freeAccountAppIDWindowDays = 7
    static let freeAccountAppIDWindowLimit = 10

    /// Exact inventory verified against pinned LiveContainer (9f1b58f4) and SideStore (6c257acf).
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
            notes: "ExtensionKit extension (explicitFileType = wrapper.extensionkit-extension); optional advisory savings: 1 App ID."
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
            notes: "Users can still import files via in-app pickers and Repos; optional advisory savings: 1 App ID."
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
    case ready(newRegistrations: Int, remainingAfter: Int)
    case readyNoRegistrationsNeeded
    case blockedActiveAppSlotLimit(neededSlots: Int, maxSlots: Int)
    case blockedIdentityMismatch(reasons: [String])
    case blockedPortalUnusable
    case blockedAmbiguousRequests(identifiers: [String])
    case blockedCapacityUnknown
    case blockedInsufficientAppIDs(needed: Int, remaining: Int, optionalExtensions: [ExtensionDescriptor])
}

struct AppIDBudgetEstimate: Equatable {
    let status: AppIDBudgetStatus
    /// Host app slots are separate from App ID registrations (extensions consume 0 active app slots).
    let activeAppSlotsUsed: Int
    let activeAppSlotsNeeded: Int
    let totalDistinctIDs: Int
    let alreadyRegisteredIDs: [String]
    let missingIDsToRegister: [String]
    let pendingUnknownIDs: [String]
    let pendingNotSentIDs: [String]
    /// Advisory only — never automatically stripped.
    let optionalExtensionsPresent: [ExtensionDescriptor]
    let optionalMissingIDs: [String]
    let potentialAppIDSavingsIfOptionalOmitted: Int
}

enum AppIDBudgetEstimator {
    static func estimate(_ req: AppIDBudgetRequest) -> AppIDBudgetEstimate {
        let bundles = req.target.bundles.sorted { $0.role < $1.role }
        let distinctRoles = Set(bundles.map(\.role))
        let optionalPresent = ExtensionInventory.optionalExtensions(in: bundles.map(\.role))
        let slotsNeeded = req.previous == nil ? req.activeHostAppsOnDevice + 1 : max(req.activeHostAppsOnDevice, 1)

        // Check identity & policy invariants before counting against the portal.
        var identityErrors: [String] = []
        guard let host = bundles.first(where: { $0.role == .host }), !host.usesHostProfile,
              !req.target.team.isEmpty, distinctRoles.count == bundles.count else {
            return makeEstimate(
                status: .blockedIdentityMismatch(reasons: ["Target identity is incomplete or contains duplicate roles."]),
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: 0,
                registered: [], missing: [], unknown: [], notSent: [],
                optionalPresent: optionalPresent, optionalMissing: []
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
            if prev.team != req.target.team {
                identityErrors.append("Team mismatch between installed copy (\(prev.team)) and target (\(req.target.team)).")
            }
            if prev.hostIdentifier?.lowercased() != host.identifier.lowercased() {
                identityErrors.append("Host bundle identifier mismatch.")
            }
            let prevByRole = Dictionary(uniqueKeysWithValues: prev.bundles.map { ($0.role, $0) })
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

        let standaloneBundles = bundles.filter { !$0.usesHostProfile }
        let totalDistinct = Set(standaloneBundles.map { $0.identifier.lowercased() }).count
        if !identityErrors.isEmpty {
            return makeEstimate(
                status: .blockedIdentityMismatch(reasons: identityErrors),
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
                registered: [], missing: [], unknown: [], notSent: [],
                optionalPresent: optionalPresent, optionalMissing: []
            )
        }

        if req.activeHostAppsOnDevice < 0 || req.maxActiveAppSlots < 0 || slotsNeeded > req.maxActiveAppSlots {
            return makeEstimate(
                status: .blockedActiveAppSlotLimit(neededSlots: max(slotsNeeded, 0), maxSlots: max(req.maxActiveAppSlots, 0)),
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
                registered: [], missing: [], unknown: [], notSent: [],
                optionalPresent: optionalPresent, optionalMissing: []
            )
        }

        // Reuse PortalSnapshot.isCurrent(_:at:) from UpdatePlan.swift.
        guard req.portal.isCurrent(req.target.team, at: req.now) else {
            return makeEstimate(
                status: .blockedPortalUnusable,
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
                registered: [], missing: [], unknown: [], notSent: [],
                optionalPresent: optionalPresent, optionalMissing: []
            )
        }

        var registered: [String] = []
        var missing: [String] = []
        var optionalMissing: [String] = []
        let optionalRoles = Set(optionalPresent.map(\.role))

        for bundle in standaloneBundles {
            if req.portal.contains(bundle.identifier) {
                registered.append(bundle.identifier)
            } else {
                missing.append(bundle.identifier)
                if optionalRoles.contains(bundle.role) {
                    optionalMissing.append(bundle.identifier)
                }
            }
        }

        // Reconcile against #23 UpdateJournal.Request entries for the same team.
        // An `.unknown` request is never treated as free or safe to repeat.
        let relevantMissingLower = Set(missing.map { $0.lowercased() })
        var unknownIDs: [String] = []
        var notSentIDs: [String] = []
        for request in req.pendingRequests where request.team == req.target.team {
            let lower = request.identifier.lowercased()
            guard relevantMissingLower.contains(lower) else { continue }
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

        if !unknownIDs.isEmpty {
            return makeEstimate(
                status: .blockedAmbiguousRequests(identifiers: unknownIDs),
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
                registered: registered, missing: missing, unknown: unknownIDs, notSent: notSentIDs,
                optionalPresent: optionalPresent, optionalMissing: optionalMissing
            )
        }

        if missing.isEmpty {
            return makeEstimate(
                status: .readyNoRegistrationsNeeded,
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
                registered: registered, missing: [], unknown: [], notSent: notSentIDs,
                optionalPresent: optionalPresent, optionalMissing: []
            )
        }

        guard let remaining = req.portal.remaining, remaining >= 0 else {
            return makeEstimate(
                status: .blockedCapacityUnknown,
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
                registered: registered, missing: missing, unknown: [], notSent: notSentIDs,
                optionalPresent: optionalPresent, optionalMissing: optionalMissing
            )
        }

        if remaining < missing.count {
            let optionalMissingBundles = bundles.filter { optionalRoles.contains($0.role) && !req.portal.contains($0.identifier) }
            let advisory = optionalMissingBundles.map { ExtensionInventory.descriptor(for: $0.role) }
            return makeEstimate(
                status: .blockedInsufficientAppIDs(needed: missing.count, remaining: remaining, optionalExtensions: advisory),
                req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
                registered: registered, missing: missing, unknown: [], notSent: notSentIDs,
                optionalPresent: optionalPresent, optionalMissing: optionalMissing
            )
        }

        return makeEstimate(
            status: .ready(newRegistrations: missing.count, remainingAfter: remaining - missing.count),
            req: req, slotsNeeded: slotsNeeded, totalDistinctIDs: totalDistinct,
            registered: registered, missing: missing, unknown: [], notSent: notSentIDs,
            optionalPresent: optionalPresent, optionalMissing: optionalMissing
        )
    }

    private static func makeEstimate(
        status: AppIDBudgetStatus,
        req: AppIDBudgetRequest,
        slotsNeeded: Int,
        totalDistinctIDs: Int,
        registered: [String],
        missing: [String],
        unknown: [String],
        notSent: [String],
        optionalPresent: [ExtensionDescriptor],
        optionalMissing: [String]
    ) -> AppIDBudgetEstimate {
        AppIDBudgetEstimate(
            status: status,
            activeAppSlotsUsed: req.activeHostAppsOnDevice,
            activeAppSlotsNeeded: slotsNeeded,
            totalDistinctIDs: totalDistinctIDs,
            alreadyRegisteredIDs: registered,
            missingIDsToRegister: missing,
            pendingUnknownIDs: unknown,
            pendingNotSentIDs: notSent,
            optionalExtensionsPresent: optionalPresent,
            optionalMissingIDs: optionalMissing,
            potentialAppIDSavingsIfOptionalOmitted: optionalMissing.count
        )
    }
}
