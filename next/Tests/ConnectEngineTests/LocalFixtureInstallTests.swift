import ConnectEngine
import ContinuumCore
import CryptoKit
import Foundation
import XCTest

final class LocalFixtureInstallTests: XCTestCase {
    private let device = DeviceRecord.ID("fixture-device")
    private let identifier = "org.continuum.next.sentinel.TEAM"
    private let now = Date(timeIntervalSince1970: 10_000)
    private let token = "7A783984-BDCC-4217-A7E7-E642AEE0BED3"

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private struct Fixture {
        let root: URL
        let staging: URL
        let journal: URL
        let candidate: LocalFixtureCandidate
        let before: LocalFixtureEvidence
    }

    private func fixture() throws -> Fixture {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        let app = staging.appendingPathComponent("Sentinel.app", isDirectory: true)
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        let info: [String: String] = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": LocalFixtureTrial.updateVersion,
                                     "CFBundleVersion": LocalFixtureTrial.updateBuild, "CFBundleExecutable": "Sentinel"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Info.plist"))
        // Inert test data, never a signed or executable app.
        let binary = Data("new fixture bytes".utf8), profileBytes = Data("mock profile".utf8)
        try binary.write(to: app.appendingPathComponent("Sentinel"))
        try profileBytes.write(to: app.appendingPathComponent("embedded.mobileprovision"))
        let hash = try LocalBundleFingerprint.read(app: app, in: staging)
        let identity = SigningIdentityRef(team: "TEAM", certificateSerial: "1234",
            expiresAt: now.addingTimeInterval(8000), keyReference: "mock-reference")
        let profile = ProfileMetadata(uuid: "mock-profile", team: "TEAM", applicationIdentifier: "TEAM." + identifier,
            expiresAt: now.addingTimeInterval(4000), certificateSerials: ["1234"], deviceCount: 1, entitlementKeys: [])
        let plan = InstallPlan(app: UUID(), source: PackageDigest(size: 17, sha256: String(repeating: "a", count: 64)),
            device: device, mode: .native, identity: identity,
            parts: [PlannedPart(path: "", originalIdentifier: "org.continuum.next.sentinel", installedIdentifier: identifier, profile: profile)],
            replacesExisting: true, transport: .local, signedPackage: hash)
        let candidate = LocalFixtureCandidate(plan: plan, app: app, executableSHA256: digest(binary), profileSHA256: digest(profileBytes))
        return Fixture(root: root, staging: staging, journal: root.appendingPathComponent("journal"), candidate: candidate,
            before: LocalFixtureEvidence(identifier: identifier, version: LocalFixtureTrial.bootstrapVersion, build: LocalFixtureTrial.bootstrapBuild,
                executableSHA256: String(repeating: "b", count: 64), profileSHA256: candidate.profileSHA256, token: token, opens: 2))
    }

    private actor Double: LocalFixtureSignatureVerifier, LocalFixtureTransport, LocalFixtureEvidenceReader {
        var target: LocalFixtureTarget
        var evidence: LocalFixtureEvidence
        var calls = 0
        var receivedFingerprint: PackageDigest?
        var reject = false
        var interrupt = false

        init(device: DeviceRecord.ID, before: LocalFixtureEvidence) {
            target = LocalFixtureTarget(device: device, identifier: before.identifier, version: before.version, build: before.build)
            evidence = before
        }

        func verify(_ candidate: LocalFixtureCandidate) async throws {
            if reject { throw EngineError(.signing, .identity, "mock verifier refusal") }
        }
        func probe(device: DeviceRecord.ID, identifier: String) async throws -> LocalFixtureTarget { target }
        func dispatch(app: URL, target: LocalFixtureTarget, expectedFingerprint: PackageDigest) async throws {
            receivedFingerprint = expectedFingerprint
            calls += 1
            if interrupt { throw EngineError(.connect, .interrupted, "mock interruption") }
        }
        func read() async throws -> LocalFixtureEvidence { evidence }

        func set(_ evidence: LocalFixtureEvidence) {
            self.evidence = evidence
            target = LocalFixtureTarget(device: target.device, identifier: evidence.identifier, version: evidence.version, build: evidence.build)
        }

        func refuseSignature() { reject = true }
        func simulateInterruption() { interrupt = true }
        func moveTarget(_ device: DeviceRecord.ID) {
            target = LocalFixtureTarget(device: device, identifier: target.identifier, version: target.version, build: target.build)
        }
    }

    private func coordinator(_ f: Fixture, _ double: Double) -> LocalFixtureInstall {
        LocalFixtureInstall(staging: f.staging, journalDirectory: f.journal, verifier: double, transport: double, reader: double)
    }

    private func after(_ f: Fixture, token: String? = nil, opens: Int = 3) -> LocalFixtureEvidence {
        LocalFixtureEvidence(identifier: identifier, version: LocalFixtureTrial.updateVersion, build: LocalFixtureTrial.updateBuild,
            executableSHA256: f.candidate.executableSHA256, profileSHA256: f.candidate.profileSHA256,
            token: token ?? self.token, opens: opens)
    }

    func testDirectoryFingerprintRejectsLinksAndChangedBytes() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        XCTAssertEqual(try LocalBundleFingerprint.read(app: f.candidate.app, in: f.staging), f.candidate.plan.signedPackage)
        let resource = f.candidate.app.appendingPathComponent("extra")
        try Data("extra".utf8).write(to: resource)
        XCTAssertNotEqual(try LocalBundleFingerprint.read(app: f.candidate.app, in: f.staging), f.candidate.plan.signedPackage)
        try FileManager.default.removeItem(at: resource)
        try FileManager.default.createSymbolicLink(at: resource, withDestinationURL: f.root)
        XCTAssertThrowsError(try LocalBundleFingerprint.read(app: f.candidate.app, in: f.staging))
        XCTAssertThrowsError(try LocalBundleFingerprint.read(app: f.candidate.app, in: f.root))
    }

    func testOneShotUpdateReconcilesAfterRestartWithMatchingEvidenceOnly() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let driver = Double(device: device, before: f.before)
        let first = coordinator(f, driver)
        let review = try await first.review(f.candidate, now: now)
        do { _ = try await first.dispatch(review, ownerConfirmed: false, now: now); XCTFail("Unconfirmed dispatch") }
        catch { }
        let beforeCalls = await driver.calls
        XCTAssertEqual(beforeCalls, 0)
        await driver.simulateInterruption()
        let result = try await first.dispatch(review, ownerConfirmed: true, now: now)
        XCTAssertEqual(result.outcome, .unknown)
        XCTAssertTrue(result.readBack.isEmpty)
        let second = coordinator(f, driver)
        do { _ = try await second.review(f.candidate, now: now); XCTFail("Retried reserved intent") }
        catch { }
        do { _ = try await second.reconcile(device: device, identifier: identifier, now: now); XCTFail("Old version was accepted") }
        catch { }
        await driver.set(after(f, token: UUID().uuidString))
        do { _ = try await second.reconcile(device: device, identifier: identifier, now: now); XCTFail("Different token accepted") }
        catch { }
        await driver.set(after(f, opens: 2))
        do { _ = try await second.reconcile(device: device, identifier: identifier, now: now); XCTFail("Unchanged count accepted") }
        catch { }
        await driver.set(after(f))
        let verified = try await second.reconcile(device: device, identifier: identifier, now: now)
        XCTAssertEqual(verified.outcome, .confirmed)
        XCTAssertEqual(verified.readBack, [identifier])
        XCTAssertNil(verified.profileExpiry)
        let calls = await driver.calls
        XCTAssertEqual(calls, 1)
        let received = await driver.receivedFingerprint
        XCTAssertEqual(received, f.candidate.plan.signedPackage)
    }

    func testReviewRefusesWrongTargetAndVerifierFailure() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let driver = Double(device: device, before: f.before)
        let engine = coordinator(f, driver)
        await driver.moveTarget(DeviceRecord.ID("wrong-device"))
        do { _ = try await engine.review(f.candidate, now: now); XCTFail("Wrong target accepted") }
        catch { }
        await driver.moveTarget(device)
        await driver.refuseSignature()
        do { _ = try await engine.review(f.candidate, now: now); XCTFail("Bad signature accepted") }
        catch { }
        let calls = await driver.calls
        XCTAssertEqual(calls, 0)
    }

    func testDispatchRechecksFreshnessAndChangedStagedBytes() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let driver = Double(device: device, before: f.before)
        let engine = coordinator(f, driver)
        let review = try await engine.review(f.candidate, now: now)
        do { _ = try await engine.dispatch(review, ownerConfirmed: true, now: now.addingTimeInterval(121)); XCTFail("Stale review accepted") }
        catch { }
        try Data("altered".utf8).write(to: f.candidate.app.appendingPathComponent("Sentinel"))
        do { _ = try await engine.dispatch(review, ownerConfirmed: true, now: now); XCTFail("Changed artifact accepted") }
        catch { }
        let calls = await driver.calls
        XCTAssertEqual(calls, 0)
    }
}
