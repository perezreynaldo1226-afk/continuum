#if os(macOS)
import ContinuumCore
import Foundation
import LibraryEngine
@testable import MacSigningAdapter
import RenewalEngine
import XCTest

final class MacRenewalScheduleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let source = PackageDigest(size: 3, sha256: String(repeating: "a", count: 64))
    private let original = "org.continuum.next.sentinel"
    private let device = DeviceRecord.ID("fixture-1")
    private let token = "7A783984-BDCC-4217-A7E7-E642AEE0BED3"

    private func setup() async throws -> (URL, AppCatalogStore, CatalogEntry) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let catalog = AppCatalogStore(fileURL: folder.appendingPathComponent("catalog.json"))
        let part = PackageReport.Part(kind: .app, path: "", identifier: original, executable: "Sentinel",
            version: "1.0", minimumOS: "16.0", architectures: ["arm64"], encrypted: false, signed: false, entitlementKeys: [])
        let report = PackageReport(digest: source, appFolder: "Sentinel.app", name: "Sentinel", parts: [part], notes: [])
        do {
            let entry = try await catalog.upsertFromReport(report, preferredMode: .native, origin: .localImport,
                stagedPackageFilename: nil, compatibilityNotes: [], at: now)
            return (folder, catalog, entry)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private func fixture(installedAt: Date, expiry: Date, opens: Int, before: Int? = nil,
                         tokenOverride: String? = nil, readAt: Date? = nil,
                         digest: PackageDigest? = nil) -> MacVerifiedFixtureInstallation {
        let evidence = DataEvidence(tokenBefore: before.map { _ in token }, countBefore: before,
            tokenAfter: tokenOverride ?? token, countAfter: opens, readAt: readAt ?? now)
        return MacVerifiedFixtureInstallation(originalIdentifier: original, source: digest ?? source,
            installation: Installation(device: device, installedIdentifier: original + ".TEAM", team: "TEAM",
                installedAt: installedAt, expiresAt: expiry, data: .nativeContainer, dataEvidence: evidence))
    }

    func testScheduleWriteFailureRecoversAfterRestartFromCatalogWithoutAnotherInstall() async throws {
        let (folder, catalog, entry) = try await setup()
        defer { try? FileManager.default.removeItem(at: folder) }
        let missing = folder.appendingPathComponent("missing", isDirectory: true)
        let file = missing.appendingPathComponent("jobs.json")
        let planner = try RenewalPlanner()
        let first = MacRenewalSchedule(catalog: catalog, engine: RenewalEngine(file: file, planner: planner))
        let verified = fixture(installedAt: now.addingTimeInterval(-1), expiry: now.addingTimeInterval(300_000), opens: 1)
        guard case .savedSchedulePending = try await first.record(verified, now: now) else {
            return XCTFail("Expected separate schedule failure after catalog saved")
        }
        let persisted = try await catalog.entry(id: entry.id)
        XCTAssertEqual(persisted?.record.installations, [verified.installation])
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: false)
        let reopened = MacRenewalSchedule(catalog: AppCatalogStore(fileURL: folder.appendingPathComponent("catalog.json")),
            engine: RenewalEngine(file: file, planner: planner))
        let repaired = try await reopened.rebuild(now: now)
        XCTAssertEqual(repaired.jobs.count, 1)
        XCTAssertEqual(repaired.jobs.first?.state, .scheduled)
        XCTAssertEqual(repaired.jobs.first?.due, now.addingTimeInterval(300_000 - planner.leadTime))
        XCTAssertEqual(repaired.names[entry.id], "Sentinel")
        let read = try await reopened.read()
        XCTAssertEqual(read.jobs, repaired.jobs)
        let after = try await catalog.entry(id: entry.id)
        XCTAssertEqual(after?.record.installations, [verified.installation])
    }

    func testCurrentEvidenceMovesDueDateAndOlderOrWrongEvidenceCannotOverwrite() async throws {
        let (folder, catalog, entry) = try await setup()
        defer { try? FileManager.default.removeItem(at: folder) }
        let planner = try RenewalPlanner()
        let engine = RenewalEngine(file: folder.appendingPathComponent("jobs.json"), planner: planner)
        let schedule = MacRenewalSchedule(catalog: catalog, engine: engine)
        let old = fixture(installedAt: now.addingTimeInterval(-10), expiry: now.addingTimeInterval(200_000), opens: 1)
        guard case .recorded(let initial) = try await schedule.record(old, now: now) else { return XCTFail("First fixture not recorded") }
        let later = fixture(installedAt: now.addingTimeInterval(-5), expiry: now.addingTimeInterval(300_000), opens: 2, before: 1)
        guard case .recorded(let updated) = try await schedule.record(later, now: now) else { return XCTFail("Renewal not recorded") }
        XCTAssertEqual(updated.jobs.first?.id, initial.jobs.first?.id)
        XCTAssertEqual(updated.jobs.first?.due, now.addingTimeInterval(300_000 - planner.leadTime))
        for invalid in [
            old,
            fixture(installedAt: now, expiry: now.addingTimeInterval(200_000), opens: 3, before: 2),
            fixture(installedAt: now, expiry: now.addingTimeInterval(400_000), opens: 3, before: 2, tokenOverride: UUID().uuidString),
            fixture(installedAt: now, expiry: now.addingTimeInterval(400_000), opens: 2, before: 1),
            fixture(installedAt: now, expiry: now, opens: 3, before: 2)
        ] {
            do { _ = try await schedule.record(invalid, now: now); XCTFail("Regressive or invalid verification accepted") }
            catch let error as EngineError { XCTAssertEqual(error.kind, .identity) }
        }
        let wrongSource = fixture(installedAt: now, expiry: now.addingTimeInterval(400_000), opens: 3, before: 2,
            digest: .init(size: 3, sha256: String(repeating: "b", count: 64)))
        guard case .sourceNotInLibrary = try await schedule.record(wrongSource, now: now) else { return XCTFail("Wrong source accepted") }
        let saved = try await catalog.entry(id: entry.id)
        XCTAssertEqual(saved?.record.installations, [later.installation])
        let read = try await schedule.read()
        XCTAssertEqual(read.jobs, updated.jobs)
    }

    func testEmptyLibraryRebuildDoesNotRequireJournalDirectory() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let catalog = AppCatalogStore(fileURL: folder.appendingPathComponent("catalog.json"))
        let engine = RenewalEngine(file: folder.appendingPathComponent("jobs.json"), planner: try RenewalPlanner())
        let schedule = MacRenewalSchedule(catalog: catalog, engine: engine)
        let rebuilt = try await schedule.rebuild(now: now)
        XCTAssertTrue(rebuilt.jobs.isEmpty)
        XCTAssertTrue(rebuilt.names.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testRebuildPreservesUnresolvedRenewal() async throws {
        let (folder, catalog, entry) = try await setup()
        defer { try? FileManager.default.removeItem(at: folder) }
        let planner = try RenewalPlanner()
        let file = folder.appendingPathComponent("jobs.json")
        let engine = RenewalEngine(file: file, planner: planner)
        let schedule = MacRenewalSchedule(catalog: catalog, engine: engine)
        let verified = fixture(installedAt: now.addingTimeInterval(-10), expiry: now.addingTimeInterval(200_000), opens: 1)
        guard case .recorded(let initial) = try await schedule.record(verified, now: now) else { return XCTFail("First fixture not recorded") }
        let job = try XCTUnwrap(initial.jobs.first)
        let identity = SigningIdentityRef(team: "TEAM", certificateSerial: "fixture",
            expiresAt: now.addingTimeInterval(500_000), keyReference: "fixture")
        let plan = InstallPlan(app: entry.id, source: source, device: device, mode: .native, identity: identity,
            parts: [.init(path: "", originalIdentifier: original, installedIdentifier: verified.installation.installedIdentifier, profile: nil)],
            replacesExisting: true, transport: .network, signedPackage: source)
        try await engine.begin(job: job.id, plan: plan, current: verified.installation, now: now)
        let rebuilt = try await schedule.rebuild(now: now.addingTimeInterval(1))
        XCTAssertEqual(rebuilt.jobs.first?.id, job.id)
        XCTAssertEqual(rebuilt.jobs.first?.state, .running)
    }
}
#endif
