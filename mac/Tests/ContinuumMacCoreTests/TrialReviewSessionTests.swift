import XCTest
@testable import ContinuumMacCore

final class TrialReviewSessionTests: XCTestCase {
    private let sentinel = String(repeating: "a", count: 64)
    private let code = Data("fixture program".utf8)
    private func package(_ profile: Data, build: String = "7") -> Data {
        var z = ZipFixture()
        z.add("Payload/Trial.app/Info.plist", PackageInspectionTests.app(DeviceTrialReportCheck.identifier, extras: ["CFBundleVersion": build]), method: 0)
        z.add("Payload/Trial.app/App", code, method: 0)
        z.add("Payload/Trial.app/embedded.mobileprovision", profile, method: 0)
        return z.bytes
    }
    private func report(_ challenge: String, profile: Data, datum: String? = nil) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "schema": 1, "challenge": challenge, "identifier": DeviceTrialReportCheck.identifier, "version": "1.0", "build": "7",
            "executableSHA256": SigningIdentityMatcher.digest(code), "profileSHA256": SigningIdentityMatcher.digest(profile),
            "sentinelSHA256": datum ?? sentinel
        ])
    }
    func testBaselineSurvivesNewCandidateAndSameVersionComparison() throws {
        var session = TrialReviewSession()
        let old = Data("old profile".utf8), renewed = Data("new profile".utf8)
        try session.select(candidate: package(old))
        let baseline = try XCTUnwrap(session.selected)
        let c = try session.newChallenge()
        XCTAssertEqual(try session.compare(report: report(c, profile: old), executable: code), .firstSample)
        XCTAssertNil(session.activeChallenge)
        XCTAssertEqual(session.baselineSummary, baseline)
        XCTAssertThrowsError(try session.compare(report: report(c, profile: old), executable: code))
        try session.select(candidate: package(renewed))
        XCTAssertEqual(session.baselineSummary, baseline)
        let next = try session.newChallenge()
        XCTAssertNotEqual(c, next)
        XCTAssertEqual(try session.compare(report: report(next, profile: renewed), executable: code), .changedProfileSameSentinel)
        XCTAssertEqual(session.baselineSummary, baseline)
    }
    func testCompareRefusalConsumesChallengeAndPreservesBaseline() throws {
        var session = TrialReviewSession()
        let profile = Data("profile".utf8)
        try session.select(candidate: package(profile))
        let first = try session.newChallenge()
        _ = try session.compare(report: report(first, profile: profile), executable: code)
        let prior = session.baselineSummary
        try session.select(candidate: package(Data("replacement".utf8)))
        let next = try session.newChallenge()
        XCTAssertThrowsError(try session.compare(report: report(next, profile: Data("replacement".utf8), datum: String(repeating: "b", count: 64)), executable: code)) {
            XCTAssertEqual($0 as? DeviceTrialReportProblem, .dataChanged)
        }
        XCTAssertNil(session.activeChallenge)
        XCTAssertNil(session.comparison)
        XCTAssertEqual(session.baselineSummary, prior)
    }
    func testInvalidReplacementAndForgetInvalidateChallenge() throws {
        var session = TrialReviewSession()
        let profile = Data("profile".utf8)
        try session.select(candidate: package(profile))
        let c = try session.newChallenge()
        _ = try session.compare(report: report(c, profile: profile), executable: code)
        _ = try session.newChallenge()
        XCTAssertThrowsError(try session.select(candidate: package(profile, build: "8"))) {
            XCTAssertEqual($0 as? TrialReviewProblem, .baselineIdentityChanged)
        }
        XCTAssertNil(session.selected)
        XCTAssertNil(session.activeChallenge)
        XCTAssertNotNil(session.baselineSummary)
        session.forgetBaseline()
        XCTAssertNil(session.baselineSummary)
        XCTAssertNoThrow(try session.select(candidate: package(profile, build: "8")))
    }
    func testReadSelectedFileBoundedAndNoLinks() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trial-review-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("fixture.bin"), link = folder.appendingPathComponent("link.bin")
        try code.write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertEqual(try TrialReviewSession.readSelectedFile(file, maximum: code.count), code)
        XCTAssertThrowsError(try TrialReviewSession.readSelectedFile(file, maximum: code.count - 1))
        XCTAssertThrowsError(try TrialReviewSession.readSelectedFile(link))
        XCTAssertThrowsError(try TrialReviewSession.readSelectedFile(folder))
    }
}
