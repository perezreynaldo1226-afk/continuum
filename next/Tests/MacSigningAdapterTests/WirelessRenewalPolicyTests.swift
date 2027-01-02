#if os(macOS)
import ContinuumCore
import Darwin
import Foundation
@testable import MacSigningAdapter
import XCTest

final class WirelessRenewalPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 10_000)
    private let token = "7A783984-BDCC-4217-A7E7-E642AEE0BED3"

    private func artifact(profile: String, expiry: Date, source: String = "source", identity: String = "cert",
                          entitlement: String = "entitlements", certificateExpiry: Date = Date(timeIntervalSince1970: 100_000),
                          version: String = "1.0", build: String = "1", identifier: String = "org.continuum.next.sentinel.TEAM",
                          team: String = "TEAM") -> SentinelTrialArtifact {
        SentinelTrialArtifact(source: PackageDigest(size: 24, sha256: source),
            signed: PackageDigest(size: 42, sha256: "signed-" + profile + "-" + source),
            identifier: identifier, version: version, build: build,
            executableSHA256: "executable-" + profile, profileSHA256: profile, profileExpiry: expiry, certificateExpiry: certificateExpiry,
            identity: identity, team: team, entitlementSHA256: entitlement)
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

    func testUpdateOnlyExactFixturePairAndUnchangedIdentityAndProfile() {
        let expiry = now.addingTimeInterval(500)
        let old = artifact(profile: "same", expiry: expiry)
        let next = artifact(profile: "same", expiry: expiry, source: "new", version: "1.1", build: "2")
        let inputs = MacFixtureUpdateInputs(original: old.source, candidate: next.source)
        XCTAssertTrue(old.permitsUpdate(to: next, inputs: inputs, now: now))
        XCTAssertFalse(old.permitsRenewal(to: next, now: now))
        XCTAssertFalse(next.permitsUpdate(to: old, inputs: inputs, now: now))
        XCTAssertFalse(old.permitsUpdate(to: next, inputs: inputs, now: expiry))
        XCTAssertFalse(old.permitsUpdate(to: next, inputs: .init(original: next.source, candidate: next.source), now: now))
        XCTAssertFalse(old.permitsUpdate(to: next, inputs: .init(original: old.source, candidate: old.source), now: now))
        for wrong in [
            artifact(profile: "same", expiry: expiry, source: "other", version: "1.1", build: "2"),
            artifact(profile: "same", expiry: expiry, source: "new", version: "1.2", build: "2"),
            artifact(profile: "same", expiry: expiry, source: "new", version: "1.1", build: "1"),
            artifact(profile: "same", expiry: expiry, source: "new", identity: "other", version: "1.1", build: "2"),
            artifact(profile: "same", expiry: expiry, source: "new", entitlement: "other", version: "1.1", build: "2"),
            artifact(profile: "other", expiry: expiry, source: "new", version: "1.1", build: "2"),
            artifact(profile: "same", expiry: expiry.addingTimeInterval(1), source: "new", version: "1.1", build: "2"),
            artifact(profile: "same", expiry: expiry, source: "new", certificateExpiry: expiry, version: "1.1", build: "2"),
            artifact(profile: "same", expiry: expiry, source: "new", version: "1.1", build: "2", identifier: "different"),
            artifact(profile: "same", expiry: expiry, source: "new", version: "1.1", build: "2", team: "different")
        ] {
            XCTAssertFalse(old.permitsUpdate(to: wrong, inputs: inputs, now: now))
        }
    }

    func testUpdateJournalReconcilesOnlyWithVersionAndPreservedDataThenAllowsRenewal() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: parent) }
        let root = parent.appendingPathComponent("trial", isDirectory: true)
        let expiry = now.addingTimeInterval(500)
        let old = artifact(profile: "same", expiry: expiry)
        let next = artifact(profile: "same", expiry: expiry, source: "new", version: "1.1", build: "2")
        let inputs = MacFixtureUpdateInputs(original: old.source, candidate: next.source)
        let before = evidence(old, opens: 2)
        let first = SentinelTrialRecord(artifact: old, baseline: nil, recordedAt: now)
        // Old JSON lacks updateInputs and must still be readable.
        let encoded = try JSONEncoder().encode(first)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("updateInputs"))
        XCTAssertEqual(try JSONDecoder().decode(SentinelTrialRecord.self, from: encoded), first)
        try SentinelTrialJournal.reserve(root, record: first)
        let child = root.appendingPathComponent("renewal", isDirectory: true)
        let attempt = SentinelTrialRecord(artifact: next, baseline: before, recordedAt: now, updateInputs: inputs)
        XCTAssertTrue(attempt.follows(first))
        XCTAssertFalse(SentinelTrialRecord(artifact: next, baseline: before, recordedAt: now).follows(first))
        try SentinelTrialJournal.reserve(child, record: attempt)
        XCTAssertThrowsError(try SentinelTrialJournal.reserve(child, record: attempt))
        XCTAssertThrowsError(try SentinelTrialJournal.current(root: root, evidence: before))
        XCTAssertThrowsError(try SentinelTrialJournal.current(root: root, evidence: evidence(next, opens: 2)))
        XCTAssertThrowsError(try SentinelTrialJournal.current(root: root, evidence: evidence(next, opens: 3, token: UUID().uuidString)))
        let after = evidence(next, opens: 3)
        XCTAssertEqual(try SentinelTrialJournal.current(root: root, evidence: after).1, attempt)
        let renewed = artifact(profile: "later", expiry: expiry.addingTimeInterval(500), source: "new", version: "1.1", build: "2")
        let later = SentinelTrialRecord(artifact: renewed, baseline: after, recordedAt: now)
        XCTAssertTrue(later.follows(attempt))
        try SentinelTrialJournal.reserve(child.appendingPathComponent("renewal", isDirectory: true), record: later)
        XCTAssertEqual(try SentinelTrialJournal.current(root: root, evidence: evidence(renewed, opens: 4)).1, later)
    }

    func testUnresolvedChildNeverLooksLikeAbsentAttempt() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: parent) }
        let root = parent.appendingPathComponent("trial", isDirectory: true)
        let old = artifact(profile: "old", expiry: now.addingTimeInterval(500))
        let before = evidence(old, opens: 3)
        try SentinelTrialJournal.reserve(root, record: SentinelTrialRecord(artifact: old, baseline: nil, recordedAt: now))
        XCTAssertEqual(try SentinelTrialJournal.current(root: root, evidence: before).1.artifact, old)
        let child = root.appendingPathComponent("renewal", isDirectory: true)
        try fm.createSymbolicLink(at: child, withDestinationURL: parent.appendingPathComponent("missing"))
        XCTAssertThrowsError(try SentinelTrialJournal.current(root: root, evidence: before))
        try fm.removeItem(at: child)
        try fm.createDirectory(at: child, withIntermediateDirectories: false)
        XCTAssertThrowsError(try SentinelTrialJournal.current(root: root, evidence: before))
        let record = child.appendingPathComponent("artifact.json")
        try fm.createSymbolicLink(at: record, withDestinationURL: root.appendingPathComponent("artifact.json"))
        XCTAssertThrowsError(try SentinelTrialJournal.current(root: root, evidence: before))
        try fm.removeItem(at: record)
        XCTAssertEqual(mkfifo(record.path, mode_t(0o600)), 0)
        XCTAssertThrowsError(try SentinelTrialJournal.current(root: root, evidence: before))
        try fm.removeItem(at: record)
        try Data(repeating: 0, count: 65_537).write(to: record)
        XCTAssertThrowsError(try SentinelTrialJournal.current(root: root, evidence: before))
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
