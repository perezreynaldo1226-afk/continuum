import CryptoKit
import XCTest
@testable import ContinuumMacCore

private struct FixtureSigner: MockSigningAdapter {
    let transform: (Data) throws -> Data
    func candidate(for source: Data) throws -> Data { try transform(source) }
}

final class SigningRehearsalTests: XCTestCase {
    private let root = "Payload/Example.app/"
    private let profile = Data("fixture profile, not Apple CMS".utf8)
    private func sha(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    private func package(candidate: Bool = false) -> ZipFixture {
        var z = ZipFixture()
        z.add(root + "Info.plist", PackageInspectionTests.app(), method: 0)
        z.add(root + "App", Data((candidate ? "mock changed program" : "original program").utf8), method: 0)
        z.add(root + "resource.txt", Data("preserve exactly".utf8), method: 0)
        if candidate {
            z.add(root + "embedded.mobileprovision", profile, method: 0)
            z.add(root + "_CodeSignature/CodeResources", Data("mock seal".utf8), method: 0)
        }
        return z
    }
    private func plan(_ bytes: Data) -> InstallPlan {
        InstallPlan(kind: .fresh, device: "fixture", appIdentifier: "com.example.app", version: "1.0", build: "7",
                    packageSHA256: sha(bytes), signedSHA256: nil, signerSHA256: String(repeating: "a", count: 64),
                    profiles: ["host": sha(profile)], budget: ResourceBudget(), before: nil)
    }
    private func check(_ original: Data, _ candidate: Data, _ why: SigningRehearsalProblem) {
        XCTAssertThrowsError(try SigningRehearsal.run(original: original, plan: plan(original),
                                                     adapter: FixtureSigner { _ in candidate })) {
            XCTAssertEqual($0 as? SigningRehearsalProblem, why)
        }
    }
    func testMockCandidateIsBoundButNeverInstallEligible() throws {
        let original = package().bytes, candidate = package(candidate: true).bytes
        let p = plan(original)
        var calls = 0
        let report = try SigningRehearsal.run(original: original, plan: p, adapter: FixtureSigner { input in
            calls += 1
            XCTAssertEqual(input, original)
            return candidate
        })
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(report.planDigest, p.digest)
        XCTAssertEqual(report.originalSHA256, sha(original))
        XCTAssertEqual(report.candidateSHA256, sha(candidate))
        XCTAssertEqual(report.candidateSize, candidate.count)
        XCTAssertFalse(report.signatureVerified)
        XCTAssertFalse(report.installEligible)
        XCTAssertNil(p.signedSHA256)
    }
    func testWrongSourceNeverCallsAdapter() {
        let original = package().bytes
        var p = plan(original)
        p.packageSHA256 = String(repeating: "b", count: 64)
        var calls = 0
        XCTAssertThrowsError(try SigningRehearsal.run(original: original, plan: p, adapter: FixtureSigner { _ in
            calls += 1; return Data()
        })) { XCTAssertEqual($0 as? SigningRehearsalProblem, .sourceMismatch) }
        XCTAssertEqual(calls, 0)
    }
    func testAlreadySignedPlanNeverCallsAdapter() {
        let original = package().bytes
        var p = plan(original); p.signedSHA256 = sha(original)
        XCTAssertThrowsError(try SigningRehearsal.run(original: original, plan: p, adapter: FixtureSigner { _ in
            XCTFail("adapter called"); return Data()
        })) { XCTAssertEqual($0 as? SigningRehearsalProblem, .invalidPlan) }
    }
    func testRepackWithoutProgramChangeIsRefused() {
        let original = package().bytes
        check(original, original, .unchangedCandidate)
        var candidate = package(candidate: true)
        candidate.items[1].data = package().items[1].data
        check(original, candidate.bytes, .unchangedCandidate)
    }
    func testResourceMutationRemovalAndAdditionAreRefused() {
        let original = package().bytes
        var changed = package(candidate: true); changed.items[2].data = Data("tampered".utf8)
        check(original, changed.bytes, .changedResources)
        var removed = package(candidate: true); removed.items.remove(at: 2)
        check(original, removed.bytes, .changedResources)
        var added = package(candidate: true); added.add(root + "new.txt", method: 0)
        check(original, added.bytes, .changedResources)
    }
    func testChangedBundleAndProfileAreRefused() {
        let original = package().bytes
        var bundle = package(candidate: true)
        bundle.items[0].data = PackageInspectionTests.app("com.other.app")
        check(original, bundle.bytes, .changedBundle)
        var wrongProfile = package(candidate: true); wrongProfile.items[3].data = Data("other profile".utf8)
        check(original, wrongProfile.bytes, .profileMismatch)
        var missing = package(candidate: true); missing.items.removeLast()
        check(original, missing.bytes, .missingSignatureFiles)
    }
    func testNestedAndAdditionalCodeAreRefused() {
        let original = package().bytes
        var nested = package(candidate: true); nested.add(root + "Frameworks/Hidden.framework/Hidden", method: 0)
        check(original, nested.bytes, .unsupportedPackage)
        var hidden = package(candidate: true); hidden.add(root + "ordinary.txt", Data([0xCF, 0xFA, 0xED, 0xFE]), method: 0)
        check(original, hidden.bytes, .unsupportedPackage)
    }
    func testBadArchiveAndAdapterFailureAreNotSuccess() {
        let original = package().bytes
        XCTAssertThrowsError(try SigningRehearsal.run(original: original, plan: plan(original),
                                                     adapter: FixtureSigner { _ in Data("not zip".utf8) }))
        XCTAssertThrowsError(try SigningRehearsal.run(original: original, plan: plan(original),
                                                     adapter: FixtureSigner { _ in throw SigningRehearsalProblem.invalidPlan })) {
            XCTAssertEqual($0 as? SigningRehearsalProblem, .adapterFailed)
        }
    }
}
