import ContinuumCore
import RenewalEngine
import Foundation
import XCTest

final class RenewalLifecycleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let digest = PackageDigest(size: 3, sha256: String(repeating: "b", count: 64))

    private func fixture() -> (AppRecord, InstallPlan) {
        let device = DeviceRecord.ID("fixture")
        let identifier = "org.continuum.next.sentinel"
        let app = AppRecord(name: "Sentinel", bundleIdentifier: identifier, version: "1",
                            source: .init(size: 1, sha256: String(repeating: "a", count: 64)), mode: .native,
                            installations: [.init(device: device, installedIdentifier: identifier, team: "TEST",
                                                  installedAt: now, expiresAt: now.addingTimeInterval(400), data: .nativeContainer)])
        let identity = SigningIdentityRef(team: "TEST", certificateSerial: "fixture", expiresAt: now.addingTimeInterval(5000),
                                          keyReference: "fixture")
        let plan = InstallPlan(app: app.id, source: app.source, device: device, mode: .native, identity: identity,
                               parts: [.init(path: "", originalIdentifier: identifier, installedIdentifier: identifier, profile: nil)],
                               replacesExisting: true, transport: .usb, signedPackage: digest)
        return (app, plan)
    }

    private func makeEngine() throws -> (URL, RenewalEngine) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return (dir, RenewalEngine(file: dir.appendingPathComponent("jobs.json"), planner: try RenewalPlanner()))
    }

    func testUnknownOutcomePersistsAndCannotRetryOrRetire() async throws {
        let (dir, engine) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (app, plan) = fixture()
        let jobs = try await engine.update(apps: [app], now: now)
        let job = try XCTUnwrap(jobs.first)
        try await engine.begin(job: job.id, plan: plan, current: app.installations[0], now: now)
        let receipt = InstallReceipt(plan: plan.id, completedAt: now, sent: digest, readBack: [], outcome: nil)
        try await engine.reconcile(job: job.id, receipt: receipt)
        let reopened = RenewalEngine(file: dir.appendingPathComponent("jobs.json"), planner: try RenewalPlanner())
        let restored = try await reopened.jobs()
        XCTAssertEqual(restored.first?.state, .failed)
        do { try await reopened.retry(job: job.id, now: now); XCTFail("Unknown outcome retried") }
        catch let error as EngineError { XCTAssertEqual(error.kind, .needsOwner) }
        do { try await reopened.retire(job: job.id); XCTFail("Unknown outcome retired") }
        catch let error as EngineError { XCTAssertEqual(error.kind, .needsOwner) }
        let resolved = InstallReceipt(plan: plan.id, completedAt: now, sent: digest, readBack: [], outcome: .notDispatched)
        try await reopened.reconcile(job: job.id, receipt: resolved)
        try await reopened.retry(job: job.id, now: now)
        let retried = try await reopened.jobs()
        XCTAssertEqual(retried.first?.state, .scheduled)
        XCTAssertNotEqual(retried.first?.id, job.id)
        let history = try await reopened.attempts()
        XCTAssertEqual(history.first?.outcome, .notDispatched)
    }

    func testVerifiedExpiryRequiredBeforeNextCycle() async throws {
        let (dir, engine) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (record, plan) = fixture()
        var app = record
        let jobs = try await engine.update(apps: [app], now: now)
        let job = try XCTUnwrap(jobs.first)
        try await engine.begin(job: job.id, plan: plan, current: app.installations[0], now: now)
        let expiry = now.addingTimeInterval(1000)
        let receipt = InstallReceipt(plan: plan.id, completedAt: now, sent: digest,
                                     readBack: [app.bundleIdentifier], outcome: .confirmed, profileExpiry: expiry)
        do { try await engine.reconcile(job: job.id, receipt: receipt); XCTFail("Missing continuity evidence accepted") }
        catch let error as EngineError { XCTAssertEqual(error.kind, .profile) }
        let evidence = DataEvidence(tokenBefore: "fixture-token", countBefore: 1, tokenAfter: "fixture-token",
                                    countAfter: 2, readAt: now.addingTimeInterval(1))
        try await engine.reconcile(job: job.id, receipt: receipt, evidence: evidence)
        let stale = try await engine.update(apps: [app], now: now)
        XCTAssertEqual(stale.first?.id, job.id)
        XCTAssertEqual(stale.first?.state, .done)
        app.installations[0].expiresAt = expiry
        let next = try await engine.update(apps: [app], now: now)
        XCTAssertEqual(next.first?.state, .scheduled)
        XCTAssertNotEqual(next.first?.id, job.id)
    }
}
