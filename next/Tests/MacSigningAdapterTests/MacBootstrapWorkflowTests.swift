#if os(macOS)
import AccountEngine
import ContinuumCore
import Foundation
import MacSigningAdapter
import XCTest

final class MacBootstrapWorkflowTests: XCTestCase {
    private let team = "ABCDEFGHIJ"
    private let digest = PackageDigest(size: 123, sha256: String(repeating: "b", count: 64))
    private var pin: BundledPhonePin {
        BundledPhonePin(revision: String(repeating: "a", count: 40), sha256: digest.sha256,
                        size: digest.size, identifier: "org.continuum.next", version: "1.0", build: "1")
    }
    private func report(identifier: String = "org.continuum.next", changed: Bool = false, signed: Bool = false) -> PackageReport {
        PackageReport(digest: changed ? PackageDigest(size: 124, sha256: digest.sha256) : digest,
                      appFolder: "Continuum.app", name: "Continuum", parts: [
            .init(kind: .app, path: "", identifier: identifier, executable: "Continuum", version: "1.0",
                  minimumOS: nil, architectures: ["arm64"], encrypted: false, signed: signed, entitlementKeys: [])
        ], notes: [])
    }

    func testOnlyExactPinnedUnsignedContinuumIsPlanned() throws {
        let parts = try MacBootstrapWorkflow.plan(report: report(), pin: pin, team: team)
        XCTAssertEqual(parts.map(\.installedIdentifier), ["org.continuum.next.ABCDEFGHIJ"])
        XCTAssertThrowsError(try MacBootstrapWorkflow.plan(report: report(identifier: "other.app"), pin: pin, team: team))
        XCTAssertThrowsError(try MacBootstrapWorkflow.plan(report: report(changed: true), pin: pin, team: team))
        XCTAssertThrowsError(try MacBootstrapWorkflow.plan(report: report(signed: true), pin: pin, team: team))
        XCTAssertThrowsError(try MacBootstrapWorkflow.plan(report: report(), pin: pin, team: "bad"))
    }

    func testCapacityIsAdvisoryAndUnknownOrPendingBlocksNewIDs() throws {
        let parts = try MacBootstrapWorkflow.plan(report: report(), pin: pin, team: team)
        let now = Date(timeIntervalSince1970: 1000)
        func snapshot(remaining: Int?, ids: [String] = [], at: Date? = nil) -> PortalSnapshot {
            PortalSnapshot(team: team, takenAt: at ?? now, isComplete: true, identifiers: ids, remaining: remaining)
        }
        let ready = try MacBootstrapWorkflow.accountCheck(parts: parts, team: team, snapshot: snapshot(remaining: 1), pending: [], now: now)
        XCTAssertTrue(ready.canFitAppIDs)
        XCTAssertEqual(ready.missing.count, 1)
        let unknown = try MacBootstrapWorkflow.accountCheck(parts: parts, team: team, snapshot: snapshot(remaining: nil), pending: [], now: now)
        XCTAssertFalse(unknown.canFitAppIDs)
        let existing = try MacBootstrapWorkflow.accountCheck(parts: parts, team: team,
            snapshot: snapshot(remaining: 0, ids: parts.map(\.installedIdentifier)), pending: [], now: now)
        XCTAssertTrue(existing.canFitAppIDs)
        let pending = AppIDRequest(team: team, identifier: parts[0].installedIdentifier, askedAt: now, state: .unknown)
        XCTAssertFalse(try MacBootstrapWorkflow.accountCheck(parts: parts, team: team,
            snapshot: snapshot(remaining: 1), pending: [pending], now: now).canFitAppIDs)
        XCTAssertThrowsError(try MacBootstrapWorkflow.accountCheck(parts: parts, team: team,
            snapshot: snapshot(remaining: 1, at: now.addingTimeInterval(-301)), pending: [], now: now))
    }
}
#endif
