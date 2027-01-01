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

    // MARK: The record on disk is the truth

    func testAStaleCopyCantSendAgain() throws {
        var r = try ready()
        let old = r
        XCTAssertEqual(try coordinator.run(&r), .corroborated)
        var copy = old
        XCTAssertThrowsError(try coordinator.run(&copy)) { XCTAssertEqual($0 as? OperationError, .staleRecord) }
        XCTAssertEqual(device.submits, 1)
        XCTAssertEqual(try stored(r).state, .corroborated)
        XCTAssertThrowsError(try coordinator.withdraw(&copy))
    }

    func testTwoClaimsAtOnceSendOnce() throws {
        let r = try ready()
        let other = OperationCoordinator(journal: try OperationJournal(folder: folder), adapter: device)
        let group = DispatchGroup()
        let lock = NSLock()
        var outcomes: [Result<OperationState, Error>] = []
        for c in [coordinator!, other] {
            group.enter()
            DispatchQueue.global().async {
                var mine = r
                let o = Result { try c.run(&mine) }
                lock.lock(); outcomes.append(o); lock.unlock()
                group.leave()
            }
        }
        group.wait()
        XCTAssertEqual(device.submits, 1)
        XCTAssertEqual(outcomes.filter { (try? $0.get()) == .corroborated }.count, 1)
        XCTAssertEqual(outcomes.filter { if case let .failure(e) = $0 { return (e as? OperationError == .staleRecord || e as? OperationError == .operationInProgress) }; return false }.count, 1)
    }

    func testAnUnreadableJournalBlocks() throws {
        _ = try coordinator.begin(OperationTests.plan)
        let r = try XCTUnwrap(coordinator.journal.all().first.flatMap { try? $0.get() })
        var copy = r
        try coordinator.withdraw(&copy)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        XCTAssertEqual(coordinator.journal.open.count, 1)
        XCTAssertThrowsError(try coordinator.begin(OperationTests.plan))
    }

    func testSettleFromDispatchRecordedNeverSends() throws {
        // A record that stops at dispatchRecorded, written as a crash would leave it.
        var r = try ready()
        let stop = SimulatedDevice()
        stop.staged = true
        var reached: OperationRecord?
        let id = r.id, journal = coordinator.journal
        stop.atSubmit = { reached = try? journal.read(id).get() }
        stop.submit = .unknown("x")
        stop.answers = []
        _ = try OperationCoordinator(journal: coordinator.journal, adapter: stop).run(&r)
        let snapshot = try XCTUnwrap(reached)
        XCTAssertEqual(snapshot.state, .dispatchRecorded)
        try coordinator.journal.write(snapshot)          // Back to how the crash left it.
        var loaded = snapshot
        let after = OperationCoordinator(journal: try OperationJournal(folder: folder), adapter: device)
        XCTAssertThrowsError(try after.run(&loaded))     // Nothing can send it again.
        XCTAssertEqual(try after.settle(&loaded), .corroborated)
        XCTAssertEqual(loaded.steps.suffix(2).map(\.state), [.awaitingEvidence, .corroborated])
        XCTAssertEqual(loaded.revision, snapshot.revision + 2)
        XCTAssertEqual(try after.journal.read(loaded.id).get(), loaded)
        XCTAssertEqual(device.submits, 0)
    }

    func testInconsistentRecordsAreDamaged() throws {
        let r = try coordinator.begin(OperationTests.plan)
        let url = coordinator.journal.url(r.id)
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        json["state"] = "dispatchRecorded"                // A state its history never reached.
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        guard case .failure(.damagedRecord) = coordinator.journal.all().first else { return XCTFail() }
        var consent = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        consent["state"] = "inspected"
        consent["consentUsed"] = true                     // A yes used that was never given.
        try JSONSerialization.data(withJSONObject: consent).write(to: url)
        guard case .failure(.damagedRecord) = coordinator.journal.all().first else { return XCTFail() }
        XCTAssertThrowsError(try coordinator.begin(OperationTests.plan))
    }

    func testAClosedIDCannotBeCreatedAgain() throws {
        let pristine = try coordinator.begin(OperationTests.plan)
        var r = pristine
        try coordinator.review(&r)
        try coordinator.authorize(&r, digest: r.planDigest)
        _ = try coordinator.run(&r)
        XCTAssertThrowsError(try coordinator.journal.create(pristine)) {
            XCTAssertEqual($0 as? OperationError, .recordAlreadyExists)
        }
        XCTAssertThrowsError(try coordinator.journal.create(r)) {
            XCTAssertEqual($0 as? OperationError, .invalidNewRecord)
        }
        XCTAssertEqual(try stored(r), r)
        XCTAssertEqual(device.submits, 1)
    }

    func testRecoveryCannotSettleAnInFlightSender() throws {
        var r = try ready()
        let id = r.id
        let journal = coordinator.journal
        let observer = SimulatedDevice()
        let other = OperationCoordinator(journal: try OperationJournal(folder: folder), adapter: observer)
        // The adapter has been entered, but has not returned its outcome. Another coordinator sees dispatchRecorded.
        device.atSubmit = {
            do {
                var copy = try journal.read(id).get()
                XCTAssertEqual(copy.state, .dispatchRecorded)
                XCTAssertThrowsError(try other.settle(&copy)) {
                    XCTAssertEqual($0 as? OperationError, .operationInProgress)
                }
                XCTAssertThrowsError(try other.begin(OperationTests.plan)) {
                    XCTAssertEqual($0 as? OperationError, .operationInProgress)
                }
                XCTAssertEqual(observer.reads, 0)
            } catch { XCTFail("Expected a readable in-flight record: \(error)") }
        }
        XCTAssertEqual(try coordinator.run(&r), .corroborated)
        XCTAssertEqual(device.submits, 1)
        XCTAssertEqual(observer.reads, 0)
        XCTAssertTrue(journal.open.isEmpty)
    }

    func testStaleSettlementDoesNotEvenReadDevice() throws {
        var r = try ready()
        device.answers = [.unknown]
        _ = try coordinator.run(&r)
        var stale = r
        device.answers = [.matchesPlan]
        _ = try coordinator.settle(&r)
        let reads = device.reads
        XCTAssertThrowsError(try coordinator.settle(&stale)) {
            XCTAssertEqual($0 as? OperationError, .staleRecord)
        }
        XCTAssertEqual(device.reads, reads)
    }

    func testExecutionLeaseExcludesASeparateProcess() throws {
        // Use the system Python as a stand-in process, not a device tool. It opens the same flock file.
        let python = "/usr/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else { throw XCTSkip("System Python unavailable") }
        let lease = folder.appendingPathComponent(".execution-lock").path
        func probe() throws -> Int32 {
            let p = BoundedProcess(executable: URL(fileURLWithPath: python), arguments: ["-c", """
                import fcntl, os, sys
                fd = os.open(sys.argv[1], os.O_RDWR)
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    sys.exit(23)
                """, lease], timeout: 5)
            guard case let .exited(status, _, _, truncated) = p.run(), !truncated else {
                XCTFail("The external lock probe did not finish")
                return -1
            }
            return status
        }
        try coordinator.journal.withExecutionLease {
            XCTAssertEqual(try probe(), 23)
        }
        XCTAssertEqual(try probe(), 0)
    }

}
