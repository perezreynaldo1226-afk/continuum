import XCTest
@testable import ContinuumMacCore

final class DeviceTrialReportTests: XCTestCase {
    private let challenge = String(repeating: "1", count: 64)
    private let sentinel = String(repeating: "2", count: 64)
    private let program = Data("fixture executable".utf8)
    private let profile = Data("fixture profile".utf8)
    private func sha(_ value: Data) -> String { SigningIdentityMatcher.digest(value) }
    private func package() -> (Data, InstallPlan) {
        var zip = ZipFixture()
        zip.add("Payload/DeviceTrial.app/Info.plist", PackageInspectionTests.app(DeviceTrialReportCheck.identifier), method: 0)
        zip.add("Payload/DeviceTrial.app/App", program, method: 0)
        zip.add("Payload/DeviceTrial.app/embedded.mobileprovision", profile, method: 0)
        let bytes = zip.bytes
        return (bytes, InstallPlan(kind: .fresh, device: "fixture", appIdentifier: DeviceTrialReportCheck.identifier, version: "1.0", build: "7",
                packageSHA256: String(repeating: "a", count: 64), signedSHA256: sha(bytes),
                signerSHA256: String(repeating: "b", count: 64), profiles: ["host": sha(profile)], budget: ResourceBudget(), before: nil))
    }
    private func report(_ changes: [String: Any] = [:]) throws -> Data {
        var dict: [String: Any] = ["schema": 1, "challenge": challenge, "identifier": DeviceTrialReportCheck.identifier,
               "version": "1.0", "build": "7", "executableSHA256": sha(program), "profileSHA256": sha(profile), "sentinelSHA256": sentinel]
        for (key, value) in changes { dict[key] = value }
        return try JSONSerialization.data(withJSONObject: dict)
    }
    func testChallengeGeneratedAndNoInstallEligibility() throws {
        let a = try DeviceTrialReportCheck.challenge(), b = try DeviceTrialReportCheck.challenge()
        XCTAssertEqual(a.count, 64); XCTAssertNotEqual(a, b)
        let (bytes, plan) = package()
        let result = try DeviceTrialReportCheck.check(report: report(), readBackExecutable: program, expectedCandidate: bytes,
                      plan: plan, challenge: challenge, previousSentinel: nil)
        XCTAssertTrue(result.controlledFixtureOnly)
        XCTAssertFalse(result.installEligible)
        XCTAssertNil(result.previousSentinelMatched)
        XCTAssertEqual(result.sentinelSHA256, sentinel)
        XCTAssertEqual(try DeviceTrialReportCheck.check(report: report(), readBackExecutable: program, expectedCandidate: bytes,
                      plan: plan, challenge: challenge, previousSentinel: sentinel).previousSentinelMatched, true)
    }
    func testStaleChallengeAndExtraFieldsBlocked() throws {
        let (bytes, plan) = package()
        XCTAssertThrowsError(try DeviceTrialReportCheck.check(report: report(["challenge": String(repeating: "0", count: 64)]),
                    readBackExecutable: program, expectedCandidate: bytes, plan: plan, challenge: challenge, previousSentinel: nil)) {
            XCTAssertEqual($0 as? DeviceTrialReportProblem, .wrongChallenge)
        }
        XCTAssertThrowsError(try DeviceTrialReportCheck.check(report: report(["unexpected": "field"]),
                    readBackExecutable: program, expectedCandidate: bytes, plan: plan, challenge: challenge, previousSentinel: nil)) {
            XCTAssertEqual($0 as? DeviceTrialReportProblem, .invalidReport)
        }
    }
    func testFalseCodeClaimAndWrongProfileBlocked() throws {
        let (bytes, plan) = package()
        XCTAssertThrowsError(try DeviceTrialReportCheck.check(report: report(), readBackExecutable: Data("wrong code".utf8),
                    expectedCandidate: bytes, plan: plan, challenge: challenge, previousSentinel: nil)) {
            XCTAssertEqual($0 as? DeviceTrialReportProblem, .wrongCode)
        }
        XCTAssertThrowsError(try DeviceTrialReportCheck.check(report: report(["profileSHA256": String(repeating: "3", count: 64)]),
                    readBackExecutable: program, expectedCandidate: bytes, plan: plan, challenge: challenge, previousSentinel: nil)) {
            XCTAssertEqual($0 as? DeviceTrialReportProblem, .wrongProfile)
        }
    }
    func testDifferentDataSentinelNeverMeansRefreshPassed() throws {
        let (bytes, plan) = package()
        XCTAssertThrowsError(try DeviceTrialReportCheck.check(report: report(), readBackExecutable: program, expectedCandidate: bytes,
                    plan: plan, challenge: challenge, previousSentinel: String(repeating: "4", count: 64))) {
            XCTAssertEqual($0 as? DeviceTrialReportProblem, .dataChanged)
        }
        var wrong = plan; wrong.appIdentifier = "com.example.other"
        XCTAssertThrowsError(try DeviceTrialReportCheck.check(report: report(), readBackExecutable: program, expectedCandidate: bytes,
                    plan: wrong, challenge: challenge, previousSentinel: nil)) {
            XCTAssertEqual($0 as? DeviceTrialReportProblem, .wrongPlan)
        }
    }
}
