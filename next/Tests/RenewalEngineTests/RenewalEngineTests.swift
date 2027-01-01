import ContinuumCore
import RenewalEngine
import XCTest

final class RenewalEngineTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func app(expiry: Date?, mode: ExecutionMode = .native) -> AppRecord {
        AppRecord(name: "Sentinel", bundleIdentifier: "org.continuum.next.sentinel", version: "1.0",
                  source: .init(size: 1, sha256: String(repeating: "a", count: 64)), mode: mode,
                  installations: [.init(device: .init("fixture"), installedIdentifier: "org.continuum.next.sentinel.TEST",
                                        team: "TEST", installedAt: now, expiresAt: expiry,
                                        data: mode == .native ? .nativeContainer : .hosted(folder: "fixture"))])
    }

    func testScheduleAndHostedExclusion() throws {
        let planner = try RenewalPlanner(leadTime: 100)
        let native = app(expiry: now.addingTimeInterval(400))
        let hosted = app(expiry: nil, mode: .hosted)
        let jobs = try planner.schedule(apps: [native, hosted], previous: [], now: now)
        XCTAssertEqual(jobs.count, 1)
        XCTAssertEqual(jobs.first?.due, now.addingTimeInterval(300))
        let again = try planner.schedule(apps: [native, hosted], previous: jobs, now: now)
        XCTAssertEqual(jobs, again)
    }

    func testUnknownExpiryNeedsOwner() throws {
        let jobs = try RenewalPlanner().schedule(apps: [app(expiry: nil)], previous: [], now: now)
        XCTAssertEqual(jobs.first?.state, .needsOwner)
        XCTAssertEqual(jobs.first?.due, now)
    }

    func testUnresolvedExecutionSurvivesEmptyInventory() throws {
        let native = app(expiry: now.addingTimeInterval(400))
        let planner = try RenewalPlanner()
        var job = try XCTUnwrap(planner.schedule(apps: [native], previous: [], now: now).first)
        job.state = .running
        XCTAssertEqual(try planner.schedule(apps: [], previous: [job], now: now), [job])
        XCTAssertEqual(try planner.schedule(apps: [native], previous: [job], now: now), [job])
    }

    func testPersistAndReopen() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("jobs.json")
        let planner = try RenewalPlanner()
        let engine = RenewalEngine(file: path, planner: planner)
        let stored = try await engine.update(apps: [app(expiry: now.addingTimeInterval(400))], now: now)
        let reopened = RenewalEngine(file: path, planner: planner)
        let loaded = try await reopened.jobs()
        XCTAssertEqual(stored, loaded)
    }
}
