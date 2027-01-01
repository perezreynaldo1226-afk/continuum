import XCTest
@testable import ContinuumMacCore

final class RefreshPlannerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let identity = RefreshIdentity(device: "fixture-device", appIdentifier: "com.example.app", version: "1", build: "1",
                                          signerSHA256: String(repeating: "a", count: 64),
                                          entitlementPolicySHA256: String(repeating: "b", count: 64),
                                          unsignedArtifactSHA256: String(repeating: "c", count: 64))
    private let route = TransportBinding(deviceReference: "fixture-device", transport: .wireless,
                                         adapter: "fixture-adapter", routeSession: "fixture-session")
    private func state(hostHours: Double = 36, shareHours: Double = 60, certHours: Double = 200,
                       id: RefreshIdentity? = nil, roles: Set<String> = ["host", "share"], complete: Bool = true,
                       unresolved: Bool = false, seen: Date? = nil) -> RefreshState {
        RefreshState(identity: id ?? identity, roles: roles,
                     profilesExpire: ["host": now.addingTimeInterval(hostHours * 3600), "share": now.addingTimeInterval(shareHours * 3600)],
                     certificateExpires: now.addingTimeInterval(certHours * 3600), observedAt: seen ?? now,
                     inventoryComplete: complete, unresolvedOperation: unresolved)
    }
    private func observation(available: Bool = true) -> RouteObservation {
        // Synthetic observation used to exercise the logic only.
        RouteObservation(binding: route, observedAt: now, reachability: available ? .available : .offline,
                         hardwareIdentityVerified: true, uniqueMatch: true, privateAuthenticatedChannel: true,
                         stageReadbackQualified: true, independentInventoryQualified: true, simulated: false)
    }

    func testEarliestRoleOrCertificateControlsSchedule() {
        XCTAssertEqual(RefreshPlanner.evaluate(state(hostHours: 100, shareHours: 72), now: now),
                       .notDue(checkAt: now.addingTimeInterval(24 * 3600)))
        XCTAssertEqual(RefreshPlanner.evaluate(state(hostHours: 100, shareHours: 72, certHours: 12), now: now),
                       .reviewRequired(.urgent, expires: now.addingTimeInterval(12 * 3600)))
        XCTAssertEqual(RefreshPlanner.evaluate(state(), now: now), .reviewRequired(.due, expires: now.addingTimeInterval(36 * 3600)))
    }
    func testUnknownExpiredOrUnresolvedNeverTriggersReview() {
        XCTAssertEqual(RefreshPlanner.evaluate(state(roles: ["host", "share", "widget"]), now: now), .blocked(.incompleteInventory))
        XCTAssertEqual(RefreshPlanner.evaluate(state(complete: false), now: now), .blocked(.incompleteInventory))
        XCTAssertEqual(RefreshPlanner.evaluate(state(hostHours: 0), now: now), .blocked(.alreadyExpired))
        XCTAssertEqual(RefreshPlanner.evaluate(state(unresolved: true), now: now), .blocked(.unresolvedPreviousOperation))
        XCTAssertEqual(RefreshPlanner.evaluate(state(seen: now.addingTimeInterval(-61)), now: now), .blocked(.staleInventory))
    }
    func testWirelessRefreshReviewRequiresBackupAndQualifiedRoute() {
        let old = state(), new = state(hostHours: 100, shareHours: 110)
        XCTAssertEqual(RefreshPlanner.review(installed: old, candidate: new, choice: route, observation: observation(),
                                             backupCorroborated: false, now: now), .blocked(.missingBackup))
        XCTAssertEqual(RefreshPlanner.review(installed: old, candidate: new, choice: route, observation: observation(available: false),
                                             backupCorroborated: true, now: now), .blocked(.routeNotReady))
        XCTAssertEqual(RefreshPlanner.review(installed: old, candidate: new, choice: route, observation: observation(),
                                             backupCorroborated: true, now: now), .reviewRequired(.due, expires: now.addingTimeInterval(36 * 3600)))
    }
    func testRefreshMustPreserveVersionCertificateArtifactAndPermissions() {
        let old = state()
        let different = RefreshIdentity(device: identity.device, appIdentifier: identity.appIdentifier, version: "2", build: identity.build,
                                        signerSHA256: identity.signerSHA256, entitlementPolicySHA256: identity.entitlementPolicySHA256,
                                        unsignedArtifactSHA256: identity.unsignedArtifactSHA256)
        XCTAssertEqual(RefreshPlanner.review(installed: old, candidate: state(hostHours: 100, shareHours: 110, id: different),
                                             choice: route, observation: observation(), backupCorroborated: true, now: now), .blocked(.changedIdentity))
        XCTAssertEqual(RefreshPlanner.review(installed: old, candidate: state(hostHours: 100, shareHours: 110, certHours: 400),
                                             choice: route, observation: observation(), backupCorroborated: true, now: now), .blocked(.changedIdentity))
    }
    func testRefreshMustActuallyExtendAllRoleCoverage() {
        let old = state()
        for new in [state(hostHours: 50, shareHours: 110), state(hostHours: 100, shareHours: 59)] {
            XCTAssertEqual(RefreshPlanner.review(installed: old, candidate: new, choice: route, observation: observation(),
                                                 backupCorroborated: true, now: now), .blocked(.insufficientExtension))
        }
    }
}
