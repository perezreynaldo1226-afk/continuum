import ContinuumCore
import Foundation
import MacUpdateLab
import XCTest

final class MacUpdateLabTests: XCTestCase {
    private func fixtures() throws -> (URL, URL) {
        let env = ProcessInfo.processInfo.environment
        guard let old = env["CONTINUUM_SENTINEL_10"], let new = env["CONTINUUM_SENTINEL_11"] else {
            throw XCTSkip("Run qualify-mac.sh to build and exercise both real Sentinel IPAs.")
        }
        return (URL(fileURLWithPath: old), URL(fileURLWithPath: new))
    }

    func testActualSentinelIPAsThroughCombinedUpdatePipeline() async throws {
        let (old, new) = try fixtures()
        let result = try await SentinelUpdateLab.run(original: old, update: new)
        XCTAssertEqual(result.versionBefore, "1.0")
        XCTAssertEqual(result.versionAfter, "1.1")
        XCTAssertNotEqual(result.originalDigest, result.candidateDigest)
        XCTAssertEqual(result.receipt.outcome, .notDispatched)
        XCTAssertTrue(result.receipt.readBack.isEmpty)
        XCTAssertEqual(result.stableIdentifier, "org.continuum.next.sentinel.LABTEAM001")
    }

    func testIdenticalAndReversedPackagesAreRefused() async throws {
        let (old, new) = try fixtures()
        for pair in [(old, old), (new, old)] {
            do {
                _ = try await SentinelUpdateLab.run(original: pair.0, update: pair.1)
                XCTFail("An invalid version transition was accepted")
            } catch SentinelUpdateLabError.wrongFixture {
                // Expected.
            }
        }
    }
}
