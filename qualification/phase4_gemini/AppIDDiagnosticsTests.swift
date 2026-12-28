import Foundation

private struct TestFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func check(_ condition: @autoclosure () throws -> Bool, _ name: String) throws {
    guard try condition() else { throw TestFailure(message: "FAIL: \(name)") }
    print("PASS: \(name)")
}

@main
struct AppIDDiagnosticsTests {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try testExtensionInventory()
        try testBudgetEstimator(now: now)
        try testSigningDiagnostics()
        print("All Phase 4 App ID, extension inventory, and signing diagnostic tests passed.")
    }

    private static func primaryBundles(prefix: String = "com.example.continuum") -> [InstalledBundle] {
        let groups: Set<String> = ["group.com.SideStore.SideStore"]
        return [
            InstalledBundle(role: .host, identifier: prefix, appGroups: groups, usesHostProfile: false),
            InstalledBundle(role: .liveProcess, identifier: prefix + ".LiveProcess", appGroups: groups, usesHostProfile: false),
            InstalledBundle(role: .launchApp, identifier: prefix + ".LaunchAppExtension", appGroups: groups, usesHostProfile: false),
            InstalledBundle(role: .share, identifier: prefix + ".ShareExtension", appGroups: groups, usesHostProfile: false),
            InstalledBundle(role: .widget, identifier: prefix + ".LiveWidget", appGroups: groups, usesHostProfile: false),
        ]
    }

    private static func testExtensionInventory() throws {
        let combined = ExtensionInventory.continuumCombined
        try check(combined.count == 5, "combined inventory has exactly 5 bundles")
        let essential = combined.filter(\.isEssential).map(\.role)
        try check(Set(essential) == Set([.host, .liveProcess]), "only host and LiveProcess are essential")
        let optional = combined.filter { !$0.isEssential }
        try check(optional.count == 3, "3 optional extensions identified")
        try check(optional.allSatisfy { !$0.featureSacrificedIfOmitted.isEmpty }, "every optional extension documents sacrificed functionality")
        let widget = ExtensionInventory.descriptor(for: .widget)
        try check(widget.bundleName == "LiveWidgetExtension.appex" && widget.packagedPath.hasSuffix("PlugIns/LiveWidgetExtension.appex"), "combined widget is LiveWidgetExtension.appex")
        try check(ExtensionInventory.standaloneSideStoreWidget.bundleName == "AltWidgetExtension.appex", "standalone SideStore widget distinguished as AltWidgetExtension.appex")
        let launch = ExtensionInventory.descriptor(for: .launchApp)
        try check(launch.packagedPath.hasSuffix("Extensions/LaunchAppExtension.appex"), "LaunchAppExtension uses Extensions/ ExtensionKit path")
        try check(ExtensionInventory.secondaryCopyBundles.count == 1 && ExtensionInventory.secondaryCopyBundles[0].appIDCost == 1, "secondary copy costs 1 App ID")
    }

    private static func testBudgetEstimator(now: Date) throws {
        let allBundles = primaryBundles()
        let allIDs = allBundles.map(\.identifier)
        let target = CopyIdentity(sequence: 2, version: "1.1", build: "2", team: "TEAM123456", bundles: allBundles)
        let prev = CopyIdentity(sequence: 1, version: "1.0", build: "1", team: "TEAM123456", bundles: allBundles)

        // 1. Quota exhausted (remaining == 0) with unchanged already-registered IDs -> readyNoRegistrationsNeeded.
        let exhaustedPortal = PortalSnapshot(team: "TEAM123456", takenAt: now, isComplete: true, identifiers: allIDs, remaining: 0)
        let renewEstimate = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, previous: prev, activeHostAppsOnDevice: 3, portal: exhaustedPortal, now: now
        ))
        try check(renewEstimate.status == .readyNoRegistrationsNeeded, "quota exhausted with unchanged registered IDs stays ready")
        try check(renewEstimate.missingIDsToRegister.isEmpty && renewEstimate.alreadyRegisteredIDs.count == 5, "all 5 IDs recognized as already registered")

        // 2. Added missing extension when remaining == 0 -> blockedInsufficientAppIDs with advisory savings (nothing stripped).
        let fourBundles = allBundles.filter { $0.role != .widget }
        let prevFour = CopyIdentity(sequence: 1, version: "1.0", build: "1", team: "TEAM123456", bundles: fourBundles)
        let fourPortal = PortalSnapshot(team: "TEAM123456", takenAt: now, isComplete: true, identifiers: fourBundles.map(\.identifier), remaining: 0)
        let addedExtEst = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, previous: prevFour, activeHostAppsOnDevice: 1, portal: fourPortal, now: now
        ))
        if case .blockedInsufficientAppIDs(let needed, let remaining, let optional) = addedExtEst.status {
            try check(needed == 1 && remaining == 0 && optional.map(\.role) == [.widget], "missing widget counts 1 new ID and reports advisory cost")
        } else {
            throw TestFailure(message: "expected blockedInsufficientAppIDs, got \(addedExtEst.status)")
        }
        try check(addedExtEst.potentialAppIDSavingsIfOptionalOmitted == 1, "advisory savings counts only missing optional ID")

        // 3. Brand-new install with 2 existing active apps and 5 remaining App IDs -> ready (consumes 1 active slot, 5 IDs).
        let emptyPortal = PortalSnapshot(team: "TEAM123456", takenAt: now, isComplete: true, identifiers: [], remaining: 5)
        let freshEst = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, activeHostAppsOnDevice: 2, portal: emptyPortal, now: now
        ))
        try check(freshEst.status == .ready(newRegistrations: 5, reservedTotal: 5, remainingAfter: 0), "fresh combined install needs 5 IDs and leaves 0")
        try check(freshEst.activeAppSlotsNeeded == 3, "fresh install consumes 1 host slot (not 5)")

        // 4. Active app slot limit (3/3 used) and Int.max overflow safety.
        let slotBlocked = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, activeHostAppsOnDevice: 3, portal: emptyPortal, now: now
        ))
        try check(slotBlocked.status == .blockedActiveAppSlotLimit(neededSlots: 4, maxSlots: 3), "active app slot limit refused separately from App IDs")

        let overflowBlocked = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, activeHostAppsOnDevice: Int.max, portal: emptyPortal, now: now
        ))
        try check(overflowBlocked.status == .blockedActiveAppSlotLimit(neededSlots: Int.max, maxSlots: 3), "Int.max active app count handled without trap")

        // 5. Partial registration (4 registered, 1 missing) counts only the demonstrably missing ID.
        let partialPortal = PortalSnapshot(team: "TEAM123456", takenAt: now, isComplete: true, identifiers: fourBundles.map(\.identifier), remaining: 2)
        let partialEst = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, previous: prevFour, activeHostAppsOnDevice: 1, portal: partialPortal, now: now
        ))
        try check(partialEst.status == .ready(newRegistrations: 1, reservedTotal: 1, remainingAfter: 1), "only 1 demonstrably missing ID counted")

        // 6. Unrelated same-team .unknown ID absent from portal reserves a slot (matches #23 UpdateJournal.register).
        let askedEarlier = now.addingTimeInterval(-60)
        let unrelatedUnknown = UpdateJournal.Request(team: "TEAM123456", identifier: "com.other.unrelated", askedAt: askedEarlier, state: .unknown)
        let oneRemainingPortal = PortalSnapshot(team: "TEAM123456", takenAt: now, isComplete: true, identifiers: fourBundles.map(\.identifier), remaining: 1)
        let unrelatedBlocked = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, previous: prevFour, activeHostAppsOnDevice: 1, portal: oneRemainingPortal,
            pendingRequests: [unrelatedUnknown], now: now
        ))
        if case .blockedInsufficientAppIDs(let needed, let remaining, _) = unrelatedBlocked.status {
            try check(needed == 2 && remaining == 1, "unrelated absent .unknown ID reserves a slot (needs 2, remaining 1)")
        } else {
            throw TestFailure(message: "expected blockedInsufficientAppIDs for unrelated unknown request, got \(unrelatedBlocked.status)")
        }
        try check(unrelatedBlocked.unrelatedPendingReservedIDs == ["com.other.unrelated"] && unrelatedBlocked.totalReservedIDs == 2, "unrelated reserved ID reported and counted")

        // Deduplication: same unrelated ID twice (different casing) only reserves 1 extra slot.
        let unrelatedDup = UpdateJournal.Request(team: "TEAM123456", identifier: "COM.OTHER.UNRELATED", askedAt: askedEarlier, state: .unknown)
        let dedupEst = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, previous: prevFour, activeHostAppsOnDevice: 1, portal: partialPortal,
            pendingRequests: [unrelatedUnknown, unrelatedDup], now: now
        ))
        try check(dedupEst.status == .ready(newRegistrations: 1, reservedTotal: 2, remainingAfter: 0), "duplicate pending IDs deduplicated case-insensitively")

        // 7. Strictly-newer portal snapshot rule: snapshots predating or equal to askedAt / checkedAt are unusable.
        let widgetID = "com.example.continuum.LiveWidget"
        let unknownAtNow = UpdateJournal.Request(team: "TEAM123456", identifier: widgetID, askedAt: now, state: .unknown)
        let staleForUnknown = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, previous: prevFour, activeHostAppsOnDevice: 1, portal: exhaustedPortal,
            pendingRequests: [unknownAtNow], now: now
        ))
        try check(staleForUnknown.status == .blockedPortalUnusable, "snapshot equal to askedAt cannot settle .unknown request")

        let checkedLater = UpdateJournal.Request(team: "TEAM123456", identifier: widgetID, askedAt: askedEarlier, state: .notSent, checks: 1, checkedAt: now)
        let staleForChecked = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, previous: prevFour, activeHostAppsOnDevice: 1, portal: partialPortal,
            pendingRequests: [checkedLater], now: now
        ))
        try check(staleForChecked.status == .blockedPortalUnusable, "snapshot predating/equal to checkedAt cannot clear .notSent request")

        // 8. Strictly newer snapshot with .unknown missing target ID -> blockedAmbiguousRequests; .notSent -> checks capacity.
        let unknownReq = UpdateJournal.Request(team: "TEAM123456", identifier: widgetID, askedAt: askedEarlier, state: .unknown)
        let ambigEst = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, previous: prevFour, activeHostAppsOnDevice: 1, portal: fourPortal,
            pendingRequests: [unknownReq], now: now
        ))
        try check(ambigEst.status == .blockedAmbiguousRequests(identifiers: [widgetID]), "unknown #23 request blocks registration as ambiguous")

        let notSentReq = UpdateJournal.Request(team: "TEAM123456", identifier: widgetID, askedAt: askedEarlier, state: .notSent)
        let notSentEst = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, previous: prevFour, activeHostAppsOnDevice: 1, portal: partialPortal,
            pendingRequests: [notSentReq], now: now
        ))
        try check(notSentEst.status == .ready(newRegistrations: 1, reservedTotal: 1, remainingAfter: 1) && notSentEst.pendingNotSentIDs == [widgetID], "notSent #23 request still requires fresh capacity check")

        // 9. Unusable portal (incomplete / stale / wrong team / duplicates) and nil remaining.
        let incomplete = PortalSnapshot(team: "TEAM123456", takenAt: now, isComplete: false, identifiers: allIDs, remaining: 5)
        let stale = PortalSnapshot(team: "TEAM123456", takenAt: now.addingTimeInterval(-301), isComplete: true, identifiers: allIDs, remaining: 5)
        let wrongTeam = PortalSnapshot(team: "OTHERTEAM1", takenAt: now, isComplete: true, identifiers: allIDs, remaining: 5)
        let dupes = PortalSnapshot(team: "TEAM123456", takenAt: now, isComplete: true, identifiers: ["com.example.continuum", "COM.EXAMPLE.CONTINUUM"], remaining: 5)
        for bad in [incomplete, stale, wrongTeam, dupes] {
            let est = AppIDBudgetEstimator.estimate(.init(variant: .primary, target: target, previous: prev, activeHostAppsOnDevice: 1, portal: bad, now: now))
            try check(est.status == .blockedPortalUnusable, "unusable portal snapshot fails closed")
        }

        let unknownCap = PortalSnapshot(team: "TEAM123456", takenAt: now, isComplete: true, identifiers: fourBundles.map(\.identifier), remaining: nil)
        let unknownCapEst = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, previous: prevFour, activeHostAppsOnDevice: 1, portal: unknownCap, now: now
        ))
        try check(unknownCapEst.status == .blockedCapacityUnknown, "nil remaining blocks when missing IDs must be registered")

        // 10. Duplicate roles in previous CopyIdentity do NOT trap Dictionary(uniqueKeysWithValues:).
        let dupPrev = CopyIdentity(sequence: 1, version: "1.0", build: "1", team: "TEAM123456", bundles: allBundles + [allBundles[0]])
        let dupPrevEst = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, previous: dupPrev, activeHostAppsOnDevice: 1, portal: exhaustedPortal, now: now
        ))
        if case .blockedIdentityMismatch = dupPrevEst.status {
            print("PASS: duplicate role in previous CopyIdentity refused without trapping")
        } else { throw TestFailure(message: "expected blockedIdentityMismatch for duplicate previous role") }

        // 11. Identity mismatch: different team, changed App Group, colliding copy ID, missing LiveProcess.
        let otherTeamTarget = CopyIdentity(sequence: 2, version: "1.1", build: "2", team: "OTHERTEAM1", bundles: allBundles)
        if case .blockedIdentityMismatch = AppIDBudgetEstimator.estimate(.init(variant: .primary, target: otherTeamTarget, previous: prev, activeHostAppsOnDevice: 1, portal: exhaustedPortal, now: now)).status {
            print("PASS: team mismatch refused")
        } else { throw TestFailure(message: "expected team mismatch") }

        let groupChangedBundles = allBundles.map {
            $0.role == .share ? InstalledBundle(role: .share, identifier: $0.identifier, appGroups: ["group.other"], usesHostProfile: false) : $0
        }
        let groupChangedTarget = CopyIdentity(sequence: 2, version: "1.1", build: "2", team: "TEAM123456", bundles: groupChangedBundles)
        if case .blockedIdentityMismatch = AppIDBudgetEstimator.estimate(.init(variant: .primary, target: groupChangedTarget, previous: prev, activeHostAppsOnDevice: 1, portal: exhaustedPortal, now: now)).status {
            print("PASS: app group policy mismatch refused")
        } else { throw TestFailure(message: "expected app group mismatch") }

        if case .blockedIdentityMismatch = AppIDBudgetEstimator.estimate(.init(variant: .primary, target: target, previous: prev, otherCopyIdentifiers: ["COM.EXAMPLE.CONTINUUM"], activeHostAppsOnDevice: 1, portal: exhaustedPortal, now: now)).status {
            print("PASS: colliding other copy identifier refused")
        } else { throw TestFailure(message: "expected identifier collision") }

        let noLiveProcess = CopyIdentity(sequence: 2, version: "1.1", build: "2", team: "TEAM123456", bundles: allBundles.filter { $0.role != .liveProcess })
        if case .blockedIdentityMismatch = AppIDBudgetEstimator.estimate(.init(variant: .primary, target: noLiveProcess, previous: prev, activeHostAppsOnDevice: 1, portal: exhaustedPortal, now: now)).status {
            print("PASS: missing LiveProcess refused")
        } else { throw TestFailure(message: "expected missing LiveProcess refusal") }

        // 12. Reservation-set delta for optional-extension savings:
        // (a) Missing optional widget with unsettled .unknown request (even with different casing)
        //     frees 0 capacity now because omitting it merely moves it to unrelatedPendingReservedIDs.
        let unknownWidgetUpper = UpdateJournal.Request(team: "TEAM123456", identifier: widgetID.uppercased(), askedAt: askedEarlier, state: .unknown)
        let unknownOptEst = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, previous: prevFour, activeHostAppsOnDevice: 1, portal: fourPortal,
            pendingRequests: [unknownWidgetUpper], now: now
        ))
        try check(unknownOptEst.optionalMissingIDs == [widgetID], "unknown pending widget stays in optionalMissingIDs")
        try check(unknownOptEst.optionalFreeableIDs.isEmpty && unknownOptEst.potentialAppIDSavingsIfOptionalOmitted == 0, "unknown pending widget promises 0 immediate savings")
        let unknownOptOmitted = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: prevFour, previous: prevFour, activeHostAppsOnDevice: 1, portal: fourPortal,
            pendingRequests: [unknownWidgetUpper], now: now
        ))
        try check(unknownOptOmitted.totalReservedIDs == unknownOptEst.totalReservedIDs - unknownOptEst.potentialAppIDSavingsIfOptionalOmitted && unknownOptOmitted.unrelatedPendingReservedIDs == [widgetID.uppercased()], "omitting unknown pending widget moves it into unrelatedPendingReservedIDs with 0 delta")

        // (b) Missing optional widget with unsettled .notSent request when remaining == 0 ->
        //     blockedInsufficientAppIDs must NOT suggest omitting widget as freeing capacity.
        let notSentOptEst = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, previous: prevFour, activeHostAppsOnDevice: 1, portal: fourPortal,
            pendingRequests: [notSentReq], now: now
        ))
        if case .blockedInsufficientAppIDs(let needed, let remaining, let optional) = notSentOptEst.status {
            try check(needed == 1 && remaining == 0 && optional.isEmpty, "notSent pending widget not suggested as freeing capacity")
        } else {
            throw TestFailure(message: "expected blockedInsufficientAppIDs for notSent pending widget, got \(notSentOptEst.status)")
        }
        try check(notSentOptEst.optionalMissingIDs == [widgetID], "notSent pending widget stays in optionalMissingIDs")
        try check(notSentOptEst.optionalFreeableIDs.isEmpty && notSentOptEst.potentialAppIDSavingsIfOptionalOmitted == 0, "notSent pending widget promises 0 immediate savings")
        let notSentOptOmitted = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: prevFour, previous: prevFour, activeHostAppsOnDevice: 1, portal: fourPortal,
            pendingRequests: [notSentReq], now: now
        ))
        try check(notSentOptOmitted.totalReservedIDs == notSentOptEst.totalReservedIDs - notSentOptEst.potentialAppIDSavingsIfOptionalOmitted && notSentOptOmitted.unrelatedPendingReservedIDs == [widgetID], "omitting notSent pending widget moves it into unrelatedPendingReservedIDs with 0 delta")

        // (c) Mixed case: 2 missing optional extensions (widget pending .notSent, share freeable) with remaining == 1 ->
        //     optionalMissingIDs has both, optionalFreeableIDs/advisory list only share, savings == 1.
        let shareID = "com.example.continuum.ShareExtension"
        let threeBundles = allBundles.filter { $0.role != .widget && $0.role != .share }
        let prevThree = CopyIdentity(sequence: 1, version: "1.0", build: "1", team: "TEAM123456", bundles: threeBundles)
        let threePortalOneLeft = PortalSnapshot(team: "TEAM123456", takenAt: now, isComplete: true, identifiers: threeBundles.map(\.identifier), remaining: 1)
        let mixedOptEst = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: target, previous: prevThree, activeHostAppsOnDevice: 1, portal: threePortalOneLeft,
            pendingRequests: [notSentReq], now: now
        ))
        if case .blockedInsufficientAppIDs(let needed, let remaining, let optional) = mixedOptEst.status {
            try check(needed == 2 && remaining == 1 && optional.map(\.role) == [.share], "mixed case suggests only the unreserved freeable extension")
        } else {
            throw TestFailure(message: "expected blockedInsufficientAppIDs for mixed optional extensions, got \(mixedOptEst.status)")
        }
        try check(mixedOptEst.optionalMissingIDs == [shareID, widgetID], "mixed case retains both missing optional IDs as future registration count")
        try check(mixedOptEst.optionalFreeableIDs == [shareID] && mixedOptEst.potentialAppIDSavingsIfOptionalOmitted == 1, "mixed case counts only freeable delta of 1")
        let mixedOptOmitted = AppIDBudgetEstimator.estimate(.init(
            variant: .primary, target: prevThree, previous: prevThree, activeHostAppsOnDevice: 1, portal: threePortalOneLeft,
            pendingRequests: [notSentReq], now: now
        ))
        try check(mixedOptOmitted.totalReservedIDs == mixedOptEst.totalReservedIDs - mixedOptEst.potentialAppIDSavingsIfOptionalOmitted && mixedOptOmitted.unrelatedPendingReservedIDs == [widgetID], "mixed case delta matches omitting all optional extensions")
    }

    private static func testSigningDiagnostics() throws {
        let cases: [(SigningErrorInput, SigningDiagnosticCategory, RetrySafety)] = [
            (.init(source: "SideSign", code: "userCancelled", transactionState: .notDispatched), .userCancelled, .afterUserAction),
            (.init(source: "UpdateJournal", code: "unansweredAppIDRequest", transactionState: .notDispatched), .ambiguousTransaction, .neverAutoRetry),
            (.init(source: "SideSign", code: "accountRepairRequired", transactionState: .notDispatched), .accountRepair, .neverAutoRetry),
            (.init(source: "SideSign", code: "requiresTwoFactorAuthentication", transactionState: .notDispatched), .twoFactor, .afterUserAction),
            (.init(source: "SideSign", code: "incorrectCredentials", transactionState: .notDispatched), .credentials, .neverAutoRetry),
            (.init(source: "SideSign", code: "invalidAnisetteData", transactionState: .notDispatched), .anisette, .afterUserAction),
            (.init(source: "SideSign", code: "maximumAppIDLimitReached", transactionState: .notDispatched), .appIDQuota, .neverAutoRetry),
            (.init(source: "SideSign", code: "bundleIdentifierUnavailable", transactionState: .notDispatched), .appIDConflict, .neverAutoRetry),
            (.init(source: "SideStore", code: "certificateRevoked", transactionState: .notDispatched), .certificate, .neverAutoRetry),
            (.init(source: "SideStore", code: "missingProvisioningProfile", transactionState: .notDispatched), .provisioning, .afterUserAction),
            (.init(source: "Minimuxer", code: "invalidPairing", transactionState: .notDispatched), .pairing, .afterUserAction),
            (.init(source: "Minimuxer", code: "noVPN", transactionState: .notDispatched), .deviceConnection, .safeReadOnlyCheck),
            (.init(source: "SideStore", code: "timedOut", transactionState: .notDispatched), .network, .safeReadOnlyCheck),
            (.init(source: "SideSign", code: "missingInfoPlist", transactionState: .notDispatched), .bundleValidation, .neverAutoRetry),
            (.init(source: "Other", code: "Authorization: Bearer abc123secret", transactionState: .notDispatched), .unknown, .neverAutoRetry),
        ]

        for (input, expectedCategory, expectedRetry) in cases {
            let diag = SigningDiagnostics.classify(input)
            try check(diag.category == expectedCategory && diag.retrySafety == expectedRetry, "classified \(expectedCategory.rawValue)")
            try check(!diag.title.isEmpty && !diag.explanation.isEmpty && !diag.recommendedActions.isEmpty, "populated guidance for \(expectedCategory.rawValue)")
        }

        // Dispatch uncertainty overrides ALL categories including userCancelled and network.
        let cancelledAfterSend = SigningDiagnostics.classify(.init(source: "SideSign", code: "userCancelled", transactionState: .dispatchedOrUncertain))
        try check(cancelledAfterSend.category == .ambiguousTransaction && cancelledAfterSend.retrySafety == .neverAutoRetry, "dispatched/uncertain overrides userCancelled")

        let timedOutAfterSend = SigningDiagnostics.classify(.init(source: "SideStore", code: "timedOut", transactionState: .dispatchedOrUncertain))
        try check(timedOutAfterSend.category == .ambiguousTransaction && timedOutAfterSend.retrySafety == .neverAutoRetry, "dispatched/uncertain overrides timedOut")

        // Unallowlisted codes containing secrets (Bearer, quoted password, JSON token, Cookie, "unlocked") are never echoed or misclassified.
        let secretCodes = [
            "Authorization: Bearer abc123secret",
            "password=\"quoted secret\"",
            "{\"token\":\"secret\"}",
            "Cookie: session=a; token=b",
            "device is unlocked",
        ]
        for raw in secretCodes {
            let diag = SigningDiagnostics.classify(.init(source: "SideStore", code: raw, transactionState: .notDispatched))
            try check(diag.category == .unknown && diag.typedCode == nil, "raw/unallowlisted code never misclassified or echoed")
        }

        // Unknown source or mismatched (source, code) pair must fail closed without typed retry guidance.
        let untrustedPairs: [(String, String)] = [
            ("untrusted", "noVPN"),
            ("untrusted", "userCancelled"),
            ("untrusted", "timedOut"),
            ("Minimuxer", "userCancelled"),
            ("SideSign", "unknownResult"),
            ("UpdateJournal", "noVPN"),
        ]
        for (source, code) in untrustedPairs {
            let diag = SigningDiagnostics.classify(.init(source: source, code: code, transactionState: .notDispatched))
            try check(diag.category == .unknown && diag.typedCode == nil && diag.retrySafety == .neverAutoRetry, "untrusted (\(source), \(code)) fails closed")
        }

        // Even with an unknown source, explicit dispatch uncertainty still returns .ambiguousTransaction with typedCode: nil.
        let unknownSourceAfterSend = SigningDiagnostics.classify(.init(source: "untrusted", code: "noVPN", transactionState: .dispatchedOrUncertain))
        try check(unknownSourceAfterSend.category == .ambiguousTransaction && unknownSourceAfterSend.typedCode == nil && unknownSourceAfterSend.retrySafety == .neverAutoRetry, "dispatched/uncertain with unknown source returns ambiguousTransaction with nil typedCode")
    }
}
