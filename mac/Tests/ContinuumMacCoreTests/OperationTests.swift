import XCTest
@testable import ContinuumMacCore

// A pretend device: scripted answers, and a count of every request, so "sent once" can be checked.
final class SimulatedDevice: InstallAdapter, @unchecked Sendable {
    var staged = true
    var submit: SubmitResult = .accepted
    var answers: [Reconciliation] = [.matchesPlan]
    var submits = 0, reads = 0
    var atSubmit: (() -> Void)?

    func stageAndVerify(_ plan: InstallPlan) throws -> Bool { staged }
    func submitOnce(_ plan: InstallPlan) -> SubmitResult { submits += 1; atSubmit?(); return submit }
    func reconcile(_ plan: InstallPlan) -> Reconciliation {
        reads += 1
        return answers.isEmpty ? .unknown : answers.removeFirst()
    }
}

final class OperationTests: XCTestCase {
    var folder: URL!
    var device: SimulatedDevice!
    var coordinator: OperationCoordinator!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ops-" + UUID().uuidString)
        device = SimulatedDevice()
        coordinator = OperationCoordinator(journal: try OperationJournal(folder: folder), adapter: device)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    static let plan = InstallPlan(kind: .update, device: "device-ref-1", appIdentifier: "com.example.app", version: "1.1", build: "2",
                                  packageSHA256: String(repeating: "a", count: 64), signedSHA256: String(repeating: "b", count: 64),
                                  signerSHA256: String(repeating: "c", count: 64), profiles: ["host": String(repeating: "d", count: 64)],
                                  budget: ResourceBudget(), before: "1.0 (1)")

    func ready() throws -> OperationRecord {
        var r = try coordinator.begin(OperationTests.plan)
        try coordinator.review(&r)
        try coordinator.authorize(&r, digest: r.planDigest)
        return r
    }

    func stored(_ r: OperationRecord) throws -> OperationRecord {
        try XCTUnwrap(coordinator.journal.all().compactMap { try? $0.get() }.first { $0.id == r.id })
    }

    func testTheWholeWay() throws {
        var r = try ready()
        XCTAssertEqual(try coordinator.run(&r), .corroborated)
        XCTAssertEqual(r.steps.map(\.state), [.inspected, .reviewed, .authorized, .staged, .dispatchRecorded, .awaitingEvidence, .corroborated])
        XCTAssertEqual(device.submits, 1)
        XCTAssertEqual(try stored(r), r)
        XCTAssertTrue(coordinator.journal.open.isEmpty)
    }

    func testTheRecordIsOnDiskBeforeTheRequest() throws {
        var r = try ready()
        var seen: OperationState?
        let id = r.id, journal = coordinator.journal
        device.atSubmit = { seen = journal.all().compactMap { try? $0.get() }.first { $0.id == id }?.state }
        _ = try coordinator.run(&r)
        XCTAssertEqual(seen, .dispatchRecorded)
    }

    func testNothingIsSentIfTheRecordCantBeWritten() throws {
        var r = try ready()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        XCTAssertThrowsError(try coordinator.run(&r))
        XCTAssertEqual(device.submits, 0)
    }

    func testAYesIsForOnePlanAndOnce() throws {
        var r = try coordinator.begin(OperationTests.plan)
        try coordinator.review(&r)
        var changed = OperationTests.plan
        changed.signedSHA256 = String(repeating: "e", count: 64)
        XCTAssertThrowsError(try coordinator.authorize(&r, digest: changed.digest)) { XCTAssertEqual($0 as? OperationError, .consentForAnotherPlan) }
        try coordinator.authorize(&r, digest: r.planDigest)
        XCTAssertThrowsError(try coordinator.authorize(&r, digest: r.planDigest))
        _ = try coordinator.run(&r)
        XCTAssertThrowsError(try coordinator.run(&r))
        XCTAssertEqual(device.submits, 1)
    }

    func testEveryPartOfThePlanChangesItsDigest() {
        let base = OperationTests.plan
        var variants: [InstallPlan] = []
        var v = base; v.device = "device-ref-2"; variants.append(v)
        v = base; v.version = "1.2"; variants.append(v)
        v = base; v.packageSHA256 = String(repeating: "f", count: 64); variants.append(v)
        v = base; v.signerSHA256 = String(repeating: "f", count: 64); variants.append(v)
        v = base; v.profiles["share"] = "x"; variants.append(v)
        v = base; v.budget.appIDs = 1; variants.append(v)
        v = base; v.kind = .fresh; variants.append(v)
        v = base; v.before = nil; variants.append(v)
        XCTAssertEqual(Set(variants.map(\.digest) + [base.digest]).count, variants.count + 1)
    }

    func testARefusalCloses() throws {
        var r = try ready()
        device.submit = .refused("0xe8008018")
        XCTAssertEqual(try coordinator.run(&r), .refused)
        XCTAssertEqual(device.reads, 0)
        XCTAssertTrue(coordinator.journal.open.isEmpty)
    }

    func testAnUnclearAnswerWaitsAndIsNeverResent() throws {
        var r = try ready()
        device.submit = .unknown("the cable came out")
        device.answers = [.unknown]
        XCTAssertEqual(try coordinator.run(&r), .awaitingEvidence)
        XCTAssertThrowsError(try coordinator.begin(OperationTests.plan)) { XCTAssertEqual($0 as? OperationError, .anotherOperationIsOpen) }
        device.answers = [.matchesPlan]
        XCTAssertEqual(try coordinator.settle(&r), .corroborated)
        XCTAssertEqual(device.submits, 1)
    }

    func testAcceptanceIsNotEvidence() throws {
        var r = try ready()
        device.answers = [.unchanged]
        XCTAssertEqual(try coordinator.run(&r), .unresolved)
        XCTAssertEqual(coordinator.journal.open.count, 1)
        device.answers = [.different]
        XCTAssertEqual(try coordinator.settle(&r), .unresolved)
        XCTAssertThrowsError(try coordinator.withdraw(&r))
        XCTAssertEqual(device.submits, 1)
    }

    func testAfterARestartTheOpenRecordStillBlocks() throws {
        var r = try ready()
        device.submit = .unknown("app quit")
        device.answers = []
        _ = try coordinator.run(&r)
        let again = OperationCoordinator(journal: try OperationJournal(folder: folder), adapter: SimulatedDevice())
        XCTAssertEqual(again.journal.open.count, 1)
        XCTAssertThrowsError(try again.begin(OperationTests.plan))
        var loaded = try stored(r)
        XCTAssertThrowsError(try again.run(&loaded))
    }

    func testFailedStagingSendsNothing() throws {
        var r = try ready()
        device.staged = false
        XCTAssertEqual(try coordinator.run(&r), .withdrawn)
        XCTAssertEqual(device.submits, 0)
    }

    func testADamagedRecordCountsAsOpen() throws {
        try Data("{".utf8).write(to: folder.appendingPathComponent(UUID().uuidString + ".json"))
        XCTAssertEqual(coordinator.journal.open.count, 1)
        XCTAssertThrowsError(try coordinator.begin(OperationTests.plan))
    }

    func testAnEditedPlanOnDiskIsDamaged() throws {
        let r = try coordinator.begin(OperationTests.plan)
        let url = coordinator.journal.url(r.id)
        let text = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "com.example.app", with: "com.example.other")
        try text.write(to: url, atomically: true, encoding: .utf8)
        guard case .failure(.damagedRecord) = coordinator.journal.all().first else { return XCTFail() }
    }

    func testFilesArePrivate() throws {
        let r = try coordinator.begin(OperationTests.plan)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: coordinator.journal.url(r.id).path)[.posixPermissions] as? Int, 0o600)
    }

    func testOnlyTheseMovesExist() throws {
        var r = OperationRecord(plan: OperationTests.plan)
        XCTAssertThrowsError(try r.move(to: .dispatchRecorded))
        XCTAssertThrowsError(try r.move(to: .authorized))
        for closed in [OperationState.corroborated, .refused, .withdrawn] { XCTAssertEqual(OperationState.next[closed], []) }
        XCTAssertFalse(OperationState.next[.dispatchRecorded]!.contains(.withdrawn))
        XCTAssertFalse(OperationState.next[.unresolved]!.contains(.withdrawn))
        XCTAssertFalse(OperationState.next.values.contains { $0.contains(.staged) && $0.contains(.dispatchRecorded) })
    }
}
