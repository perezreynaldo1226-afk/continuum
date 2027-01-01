#if os(macOS)
import ContinuumCore
import Foundation
@testable import MacSigningAdapter
import XCTest

final class WirelessRenewalPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 10_000)
    private let token = "7A783984-BDCC-4217-A7E7-E642AEE0BED3"

    private func artifact(profile: String, expiry: Date, source: String = "source", identity: String = "cert",
                          entitlement: String = "entitlements", certificateExpiry: Date = Date(timeIntervalSince1970: 100_000)) -> SentinelTrialArtifact {
        SentinelTrialArtifact(source: PackageDigest(size: 24, sha256: source),
            signed: PackageDigest(size: 42, sha256: "signed-" + profile),
            identifier: "org.continuum.next.sentinel.TEAM", version: "1.0", build: "1",
            executableSHA256: "executable-" + profile, profileSHA256: profile, profileExpiry: expiry, certificateExpiry: certificateExpiry,
            identity: identity, team: "TEAM", entitlementSHA256: entitlement)
    }

    private func evidence(_ artifact: SentinelTrialArtifact, opens: Int, token: String? = nil) -> SentinelEvidence {
        SentinelEvidence(schema: 1, identifier: artifact.identifier, version: artifact.version, build: artifact.build,
                         executableSHA256: artifact.executableSHA256, profileSHA256: artifact.profileSHA256,
                         token: token ?? self.token, opens: opens)
    }

    func testOnlyNewProfileWithSameSourceIdentityAndEntitlements() {
        let old = artifact(profile: "old", expiry: now.addingTimeInterval(500))
        let expiry = now.addingTimeInterval(1000)
        XCTAssertTrue(old.permitsRenewal(to: artifact(profile: "new", expiry: expiry), now: now))
        XCTAssertFalse(old.permitsRenewal(to: artifact(profile: "new", expiry: expiry, source: "other"), now: now))
        XCTAssertFalse(old.permitsRenewal(to: artifact(profile: "new", expiry: expiry, identity: "other"), now: now))
        XCTAssertFalse(old.permitsRenewal(to: artifact(profile: "new", expiry: expiry, entitlement: "other"), now: now))
        XCTAssertFalse(old.permitsRenewal(to: artifact(profile: "old", expiry: expiry), now: now))
        XCTAssertFalse(old.permitsRenewal(to: artifact(profile: "new", expiry: old.profileExpiry), now: now))
        let limited = artifact(profile: "old", expiry: expiry, certificateExpiry: old.profileExpiry)
        XCTAssertFalse(limited.permitsRenewal(to: artifact(profile: "new", expiry: expiry.addingTimeInterval(500),
                                                           certificateExpiry: old.profileExpiry), now: now))
    }

    func testJournalBlocksRetryAndRequiresNewProfileAndContinuity() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: parent) }
        let root = parent.appendingPathComponent("trial", isDirectory: true)
        let old = artifact(profile: "old", expiry: now.addingTimeInterval(500))
        let next = artifact(profile: "new", expiry: now.addingTimeInterval(1000))
        let before = evidence(old, opens: 3)
        try SentinelTrialJournal.reserve(root, record: SentinelTrialRecord(artifact: old, baseline: nil, recordedAt: now))
        XCTAssertEqual(try SentinelTrialJournal.current(root: root, evidence: before).1.artifact, old)
        let child = root.appendingPathComponent("renewal", isDirectory: true)
        let attempt = SentinelTrialRecord(artifact: next, baseline: before, recordedAt: now)
        try SentinelTrialJournal.reserve(child, record: attempt)
        XCTAssertThrowsError(try SentinelTrialJournal.reserve(child, record: attempt))
        XCTAssertThrowsError(try SentinelTrialJournal.current(root: root, evidence: before))
        XCTAssertThrowsError(try SentinelTrialJournal.current(root: root, evidence: evidence(next, opens: 3)))
        XCTAssertThrowsError(try SentinelTrialJournal.current(root: root, evidence: evidence(next, opens: 4, token: UUID().uuidString)))
        XCTAssertEqual(try SentinelTrialJournal.current(root: root, evidence: evidence(next, opens: 4)).1.artifact, next)
    }
}
#endif
