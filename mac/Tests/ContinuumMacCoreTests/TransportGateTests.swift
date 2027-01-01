import XCTest
@testable import ContinuumMacCore

private final class FixtureRouteAdapter: InstallAdapter, RouteObservationProviding, @unchecked Sendable {
    var observations: [RouteObservation] = []
    var staged = 0, submitted = 0, reconciled = 0
    func observeRoute(for plan: InstallPlan) -> RouteObservation? {
        observations.isEmpty ? nil : observations.removeFirst()
    }
    func stageAndVerify(_ plan: InstallPlan) throws -> Bool { staged += 1; return true }
    func submitOnce(_ plan: InstallPlan) -> SubmitResult { submitted += 1; return .accepted }
    func reconcile(_ plan: InstallPlan) -> Reconciliation { reconciled += 1; return .matchesPlan }
}

final class TransportGateTests: XCTestCase {
    private let route = TransportBinding(deviceReference: "fixture-device", transport: .wireless,
                                         adapter: "fixture-adapter", routeSession: "session-1")
    private func plan() -> InstallPlan {
        InstallPlan(kind: .fresh, device: route.deviceReference, appIdentifier: "com.example.app", version: "1", build: "1",
                    packageSHA256: String(repeating: "a", count: 64), signedSHA256: String(repeating: "b", count: 64),
                    signerSHA256: String(repeating: "c", count: 64), profiles: ["host": String(repeating: "d", count: 64)],
                    budget: ResourceBudget(), before: nil, transportBinding: route)
    }
    private func observation(binding: TransportBinding? = nil, date: Date = Date(), reachability: RouteReachability = .available,
                             identity: Bool = true, unique: Bool = true, authenticated: Bool = true,
                             readback: Bool = true, inventory: Bool = true, simulated: Bool = false) -> RouteObservation {
        // Synthetic observations stand in for a qualified adapter to test the gates.
        RouteObservation(binding: binding ?? route, observedAt: date, reachability: reachability,
                         hardwareIdentityVerified: identity, uniqueMatch: unique,
                         privateAuthenticatedChannel: authenticated, stageReadbackQualified: readback,
                         independentInventoryQualified: inventory, simulated: simulated)
    }
    private func usb() -> TransportBinding {
        TransportBinding(deviceReference: route.deviceReference, transport: .usb, adapter: route.adapter, routeSession: route.routeSession)
    }
    func testRouteChoiceIsBoundToPlan() {
        let p = plan()
        var changed = p; changed.transportBinding = usb()
        XCTAssertNotEqual(p.digest, changed.digest)
        changed.transportBinding = nil
        XCTAssertNotEqual(p.digest, changed.digest)
    }
    func testWirelessNoImplicitUSBOrSessionFallback() {
        let now = Date()
        XCTAssertEqual(TransportGate.evaluate(plan: plan(), observation: observation(date: now), now: now), .readyForReview)
        XCTAssertEqual(TransportGate.evaluate(plan: plan(), observation: observation(binding: usb(), date: now), now: now), .blocked(.wrongDeviceOrRoute))
        let other = TransportBinding(deviceReference: route.deviceReference, transport: .wireless,
                                     adapter: route.adapter, routeSession: "other")
        XCTAssertEqual(TransportGate.evaluate(plan: plan(), observation: observation(binding: other, date: now), now: now), .blocked(.wrongDeviceOrRoute))
    }
    func testUnqualifiedOrStaleObservationsCannotBeReady() {
        let now = Date()
        for (o, reason) in [
            (observation(date: now.addingTimeInterval(-61)), TransportBlocker.staleObservation),
            (observation(date: now.addingTimeInterval(1)), .staleObservation),
            (observation(date: now, reachability: .locked), .unavailable),
            (observation(date: now, identity: false), .identityUncertain),
            (observation(date: now, unique: false), .identityUncertain),
            (observation(date: now, authenticated: false), .unauthenticatedChannel),
            (observation(date: now, readback: false), .uploadReadbackUnqualified),
            (observation(date: now, inventory: false), .independentInventoryUnqualified),
            (observation(date: now, simulated: true), .simulatedOnly)
        ] {
            XCTAssertEqual(TransportGate.evaluate(plan: plan(), observation: o, now: now), .blocked(reason))
        }
    }

    private func ready(_ adapter: FixtureRouteAdapter, folder: URL) throws -> (OperationCoordinator, OperationRecord) {
        let coordinator = OperationCoordinator(journal: try OperationJournal(folder: folder), adapter: adapter)
        var record = try coordinator.begin(plan())
        try coordinator.review(&record)
        try coordinator.authorize(&record, digest: record.planDigest)
        return (coordinator, record)
    }
    private func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("route-test-" + UUID().uuidString)
    }

    func testWrongRouteBeforeStageDoesNotUseConsent() throws {
        let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let adapter = FixtureRouteAdapter()
        adapter.observations = [observation(binding: usb())]
        var (coordinator, record) = try ready(adapter, folder: dir)
        XCTAssertThrowsError(try coordinator.run(&record)) {
            XCTAssertEqual($0 as? OperationError, .transportNotReady(.wrongDeviceOrRoute))
        }
        XCTAssertFalse(record.consentUsed)
        XCTAssertEqual(adapter.staged, 0)
        XCTAssertEqual(adapter.submitted, 0)
    }
    func testRouteChangesAfterStageNeverDispatch() throws {
        let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let adapter = FixtureRouteAdapter()
        adapter.observations = [observation(), observation(binding: usb())]
        var (coordinator, record) = try ready(adapter, folder: dir)
        XCTAssertEqual(try coordinator.run(&record), .withdrawn)
        XCTAssertEqual(adapter.staged, 1)
        XCTAssertEqual(adapter.submitted, 0)
    }
    func testLostRouteAfterDispatchKeepsRecordOpenAndNeverResends() throws {
        let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let adapter = FixtureRouteAdapter()
        adapter.observations = [observation(), observation(), observation(reachability: .offline)]
        var (coordinator, record) = try ready(adapter, folder: dir)
        XCTAssertThrowsError(try coordinator.run(&record)) {
            XCTAssertEqual($0 as? OperationError, .transportNotReady(.unavailable))
        }
        XCTAssertEqual(record.state, .awaitingEvidence)
        XCTAssertEqual(adapter.submitted, 1)
        XCTAssertEqual(adapter.reconciled, 0)
        adapter.observations = [observation()]
        XCTAssertEqual(try coordinator.settle(&record), .corroborated)
        XCTAssertEqual(adapter.submitted, 1)
        XCTAssertEqual(adapter.reconciled, 1)
    }
}
