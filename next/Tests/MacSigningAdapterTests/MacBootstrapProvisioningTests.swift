#if os(macOS)
import AccountEngine
import Foundation
import MacSigningAdapter
import XCTest

final class MacBootstrapProvisioningTests: XCTestCase {
    func testConsentRequiresExactFreshScopeAndUnchangedMissingIDs() throws {
        let id = "org.continuum.next.ABCDEFGHIJ", now = Date(timeIntervalSince1970: 1000)
        func consent(_ action: AccountMutationAction, summary: String? = nil, yes: Bool = true) -> AccountMutationConsent {
            AccountMutationConsent(action: action, summary: summary ?? id, ownerConfirmed: yes, confirmedAt: now)
        }
        func validate(_ missing: [String], _ fresh: [String], _ registration: AccountMutationConsent?,
                      _ profile: AccountMutationConsent, age: TimeInterval = 30) throws {
            try MacBootstrapProvisioning.validateConsent(identifier: id, missing: missing, freshMissing: fresh,
                reviewedAt: now.addingTimeInterval(-age), now: now, registration: registration, profile: profile)
        }
        let profile = consent(.provisionProfile), registration = consent(.registerAppID)
        XCTAssertNoThrow(try validate([], [], nil, profile))
        XCTAssertNoThrow(try validate([id], [id], registration, profile))
        XCTAssertThrowsError(try validate([], [id], nil, profile))
        XCTAssertThrowsError(try validate([id], [], registration, profile))
        XCTAssertThrowsError(try validate([id], [id], nil, profile))
        XCTAssertThrowsError(try validate([], [], registration, profile))
        XCTAssertThrowsError(try validate([id], [id], consent(.registerAppID, summary: "other"), profile))
        XCTAssertThrowsError(try validate([], [], nil, consent(.provisionProfile, yes: false)))
        XCTAssertThrowsError(try validate([], [], nil, profile, age: 121))
        XCTAssertThrowsError(try validate([], [], nil, profile, age: -1))
    }

    func testAttemptReservationSurvivesRepeatedRequests() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let team = "ABCDEFGHIJ"
        XCTAssertThrowsError(try MacBootstrapProvisioning.reserve(identifier: "other", team: team, directory: folder))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        try MacBootstrapProvisioning.reserve(identifier: "org.continuum.next." + team, team: team, directory: folder)
        XCTAssertThrowsError(try MacBootstrapProvisioning.reserve(identifier: "org.continuum.next." + team, team: team, directory: folder))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
    }
}
#endif
