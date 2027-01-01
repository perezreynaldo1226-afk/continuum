import XCTest
@testable import ContinuumMacCore

final class ReadinessTests: XCTestCase {
    func testUnknownFactsBlockReview() {
        let plan = InstallReadiness(kind: .fresh)
        XCTAssertFalse(plan.readyForReview)
        XCTAssertEqual(plan.outstanding.count, 5)
    }

    func testUpdateRequiresBackupAndEveryFact() {
        var plan = InstallReadiness(kind: .update)
        for fact in Requirement.allCases where fact != .backup {
            plan.record(.confirmed, for: fact)
        }
        XCTAssertEqual(plan.outstanding, [.backup])
        plan.record(.confirmed, for: .backup)
        XCTAssertTrue(plan.readyForReview)
        plan.record(.failed, for: .pairing)
        XCTAssertFalse(plan.readyForReview)
    }

    func testFreshDoesNotRequireBackup() {
        var plan = InstallReadiness(kind: .fresh)
        for fact in Requirement.allCases where fact != .backup {
            plan.record(.confirmed, for: fact)
        }
        XCTAssertTrue(plan.readyForReview)
    }

    func testToolchainClassification() {
        XCTAssertEqual(ToolchainProbe.classify(exitedNormally: true, status: 0), .available)
        XCTAssertEqual(ToolchainProbe.classify(exitedNormally: true, status: 1), .unavailable)
        XCTAssertEqual(ToolchainProbe.classify(exitedNormally: false, status: 0), .unableToRun)
    }
}
