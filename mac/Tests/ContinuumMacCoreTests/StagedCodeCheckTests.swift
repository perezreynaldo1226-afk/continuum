import CryptoKit
import XCTest
@testable import ContinuumMacCore

final class StagedCodeCheckTests: XCTestCase {
    private let root = "Payload/Example.app/"
    private let profile = Data("synthetic fixture profile".utf8)

    private func sha(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private func package() -> ZipFixture {
        var z = ZipFixture()
        z.folder("Payload/")
        z.folder(root)
        z.add(root + "Info.plist", PackageInspectionTests.app(), method: 0)
        z.add(root + "App", Data("fixture program, not valid code".utf8), method: 0)
        z.add(root + "resource.txt", Data("resource".utf8), method: 0)
        z.add(root + "embedded.mobileprovision", profile, method: 0)
        z.add(root + "_CodeSignature/CodeResources", Data("fixture seal".utf8), method: 0)
        return z
    }

    private func plan(_ bytes: Data) -> InstallPlan {
        InstallPlan(kind: .fresh, device: "fixture", appIdentifier: "com.example.app", version: "1.0", build: "7",
                    packageSHA256: String(repeating: "b", count: 64), signedSHA256: sha(bytes),
                    signerSHA256: String(repeating: "a", count: 64), profiles: ["host": sha(profile)],
                    budget: ResourceBudget(), before: nil)
    }

    private var ok: ProcessOutcome { .exited(status: 0, stdout: Data(), stderr: Data(), truncated: false) }

    private func app(_ command: BoundedProcess) -> URL {
        URL(fileURLWithPath: command.arguments.last ?? "")
    }

    func testPrivateStagingAndCleanupAreBoundToCandidate() throws {
        let bytes = package().bytes, p = plan(bytes)
        var staged: URL?
        let report = try StagedCodeCheck.probe(candidate: bytes, plan: p) { command in
            let url = self.app(command)
            staged = url.deletingLastPathComponent()
            XCTAssertEqual(command.executable.path, "/usr/bin/codesign")
            XCTAssertEqual(Array(command.arguments.dropLast()), ["--verify", "--strict", "--all-architectures", "--verbose=2"])
            XCTAssertEqual(command.timeout, 30)
            XCTAssertEqual(try? Data(contentsOf: url.appendingPathComponent("embedded.mobileprovision")), self.profile)
            let mode = try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(mode?.intValue, 0o700)
            return self.ok
        }
        XCTAssertEqual(report.candidateSHA256, sha(bytes))
        XCTAssertEqual(report.planDigest, p.digest)
        XCTAssertEqual(report.checkedFiles, 5)
        XCTAssertFalse(report.systemToolUsed)
        XCTAssertFalse(report.identityMatched)
        XCTAssertFalse(report.installEligible)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(staged).path))
    }

    func testWrongDigestAndWrongProfileNeverRunTool() {
        let bytes = package().bytes
        var p = plan(bytes); p.signedSHA256 = String(repeating: "c", count: 64)
        XCTAssertThrowsError(try StagedCodeCheck.probe(candidate: bytes, plan: p) { _ in
            XCTFail("tool called"); return self.ok
        }) { XCTAssertEqual($0 as? StagedCodeCheckProblem, .wrongCandidate) }
        p = plan(bytes); p.profiles["host"] = String(repeating: "c", count: 64)
        XCTAssertThrowsError(try StagedCodeCheck.probe(candidate: bytes, plan: p) { _ in
            XCTFail("tool called"); return self.ok
        }) { XCTAssertEqual($0 as? StagedCodeCheckProblem, .wrongProfile) }
    }

    func testWrongIdentityAndMissingCandidateDigestNeverRunTool() {
        let bytes = package().bytes
        var p = plan(bytes); p.appIdentifier = "com.other"
        XCTAssertThrowsError(try StagedCodeCheck.probe(candidate: bytes, plan: p) { _ in
            XCTFail("tool called"); return self.ok
        }) { XCTAssertEqual($0 as? StagedCodeCheckProblem, .wrongCandidate) }
        p = plan(bytes); p.signedSHA256 = nil
        XCTAssertThrowsError(try StagedCodeCheck.probe(candidate: bytes, plan: p) { _ in
            XCTFail("tool called"); return self.ok
        }) { XCTAssertEqual($0 as? StagedCodeCheckProblem, .invalidPlan) }
    }

    func testNestedCodeAndOutsidePayloadNeverRunTool() {
        for name in [root + "Frameworks/Hidden.framework/Hidden", "outside.txt", root + "extra.dylib"] {
            var z = package(); z.add(name, method: 0)
            let bytes = z.bytes
            XCTAssertThrowsError(try StagedCodeCheck.probe(candidate: bytes, plan: plan(bytes)) { _ in
                XCTFail("tool called"); return self.ok
            }) { XCTAssertEqual($0 as? StagedCodeCheckProblem, .unsupportedLayout) }
        }
    }

    func testAllUnsuccessfulToolOutcomesFailAndCleanUp() throws {
        let bytes = package().bytes
        let outcomes: [(ProcessOutcome, StagedCodeCheckProblem)] = [
            (.timedOut, .localCheckIncomplete), (.couldNotStart, .localCheckUnavailable),
            (.signaled(9), .localCheckIncomplete), (.outputIncomplete(status: 0), .localCheckIncomplete),
            (.exited(status: 1, stdout: Data(), stderr: Data(), truncated: false), .localCheckFailed),
            (.exited(status: 0, stdout: Data(), stderr: Data(), truncated: true), .localCheckIncomplete)]
        for (outcome, expected) in outcomes {
            var staged: URL?
            XCTAssertThrowsError(try StagedCodeCheck.probe(candidate: bytes, plan: plan(bytes)) { command in
                staged = self.app(command).deletingLastPathComponent()
                return outcome
            }) { XCTAssertEqual($0 as? StagedCodeCheckProblem, expected) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(staged).path))
        }
    }

    func testChangedBytesAndUnexpectedFilesAreRejected() {
        let bytes = package().bytes
        for mutate in [true, false] {
            XCTAssertThrowsError(try StagedCodeCheck.probe(candidate: bytes, plan: plan(bytes)) { command in
                let file = self.app(command).appendingPathComponent(mutate ? "resource.txt" : "unexpected.txt")
                do { try Data("modified".utf8).write(to: file) }
                catch { XCTFail("fixture mutation failed"); return .couldNotStart }
                return self.ok
            }) { XCTAssertEqual($0 as? StagedCodeCheckProblem, .stagedBytesChanged) }
        }
    }

    func testSymlinkAndChangedPermissionsAreRejected() {
        let bytes = package().bytes
        for link in [true, false] {
            XCTAssertThrowsError(try StagedCodeCheck.probe(candidate: bytes, plan: plan(bytes)) { command in
                let folder = self.app(command), file = folder.appendingPathComponent("resource.txt")
                do {
                    if link {
                        try FileManager.default.removeItem(at: file)
                        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: folder.appendingPathComponent("Info.plist"))
                    } else {
                        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
                    }
                } catch { XCTFail("fixture mutation failed"); return .couldNotStart }
                return self.ok
            }) { XCTAssertEqual($0 as? StagedCodeCheckProblem, .stagedBytesChanged) }
        }
    }

    // No account/key/device. Apple's real verifier must reject a synthetic
    // program presented as signed; a fake successful runner cannot stand in.
    func testRealCodesignRejectsUnsignedFixture() throws {
        let bytes = package().bytes
        XCTAssertThrowsError(try StagedCodeCheck.probe(candidate: bytes, plan: plan(bytes))) {
            XCTAssertEqual($0 as? StagedCodeCheckProblem, .localCheckFailed)
        }
    }

    // Compile and locally ad-hoc sign our own minimal iOS program. No Apple
    // account, real signing identity, credentials, device or network explicitly
    // invoked. A real static code check must accept the sealed fixture; its
    // synthetic embedded profile does not authorize installation.
    func testRealAdHocSignedIOSFixture() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("continuum-adhoc-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = folder.appendingPathComponent("Example.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        let source = folder.appendingPathComponent("main.c")
        let executable = app.appendingPathComponent("App")
        try Data("int main(void) { return 0; }".utf8).write(to: source)
        try PackageInspectionTests.app(extras: ["CFBundlePackageType": "APPL", "CFBundleSupportedPlatforms": ["iPhoneOS"]])
            .write(to: app.appendingPathComponent("Info.plist"))
        try Data("resource".utf8).write(to: app.appendingPathComponent("resource.txt"))
        try profile.write(to: app.appendingPathComponent("embedded.mobileprovision"))
        func run(_ tool: String, _ arguments: [String], file: StaticString = #filePath, line: UInt = #line) throws {
            let command = BoundedProcess(executable: URL(fileURLWithPath: tool), arguments: arguments, timeout: 60, limit: 256 * 1024)
            guard case let .exited(status, _, _, truncated) = command.run(), status == 0, !truncated else {
                XCTFail("local fixture tool failed: " + URL(fileURLWithPath: tool).lastPathComponent, file: file, line: line)
                throw StagedCodeCheckProblem.localCheckFailed
            }
        }
        try run("/usr/bin/xcrun", ["--sdk", "iphoneos", "clang", "-target", "arm64-apple-ios15.0", "-o", executable.path, source.path])
        try run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", "--identifier", "com.example.app", app.path])
        let signed = try Data(contentsOf: executable)
        let claims = try CodeSignatureReader.claims(signed)
        XCTAssertEqual(claims.identifier, "com.example.app")
        XCTAssertEqual(claims.kind, .adhoc)
        var archive = ZipFixture()
        for name in ["Info.plist", "App", "resource.txt", "embedded.mobileprovision", "_CodeSignature/CodeResources"] {
            archive.add(root + name, try Data(contentsOf: app.appendingPathComponent(name)), method: 0)
        }
        let bytes = archive.bytes
        let report = try StagedCodeCheck.probe(candidate: bytes, plan: plan(bytes))
        XCTAssertTrue(report.systemToolUsed)
        XCTAssertFalse(report.identityMatched)
        XCTAssertFalse(report.installEligible)
        // Re-sign through the actual local staging + packaging implementation
        // using a new synthetic profile and deliberately different entitlement.
        let renewed = Data("renewed synthetic fixture profile".utf8)
        let entitlements = PackageInspectionTests.plist(["get-task-allow": true,
            "application-identifier": "FIXTURE.com.example.app", "com.apple.developer.team-identifier": "FIXTURE"])
        var draft = plan(bytes)
        draft.packageSHA256 = sha(bytes)
        draft.signedSHA256 = nil
        draft.signerSHA256 = LocalSigningTrial.fixtureSigner
        draft.profiles = ["host": sha(renewed)]
        draft.signingPolicy = SigningPolicy(team: "FIXTURE", applicationIdentifier: "FIXTURE.com.example.app",
                                            entitlementsSHA256: sha(entitlements))
        let result = try LocalSigningTrial.sign(original: bytes, replacementProfile: renewed, entitlements: entitlements, draft: draft)
        XCTAssertTrue(result.systemSignerUsed)
        XCTAssertFalse(result.installEligible)
        XCTAssertTrue(result.staticVerification.systemToolUsed)
        XCTAssertFalse(result.staticVerification.identityMatched)
        XCTAssertFalse(result.equivalence.installEligible)
        XCTAssertEqual(result.equivalence.originalSHA256, sha(signed))
        XCTAssertEqual(result.candidateSHA256, sha(result.candidate))
        let signedZip = try ZipArchive(data: result.candidate)
        let replacement = try signedZip.read(try XCTUnwrap(signedZip.entries.first { $0.name == root + "App" }))
        let newProfile = try signedZip.read(try XCTUnwrap(signedZip.entries.first { $0.name == root + "embedded.mobileprovision" }))
        XCTAssertNotEqual(signed, replacement)
        XCTAssertEqual(newProfile, renewed)
        XCTAssertEqual(result.equivalence.candidateSHA256, sha(replacement))
        // Original source path and source archive are never mutated.
        XCTAssertEqual(try Data(contentsOf: executable), signed)
        XCTAssertEqual(try Data(contentsOf: app.appendingPathComponent("embedded.mobileprovision")), profile)
        var finalPlan = draft; finalPlan.signedSHA256 = result.candidateSHA256
        XCTAssertThrowsError(try SigningRehearsal.qualifyEquivalence(original: bytes, candidate: bytes, plan: finalPlan))

        var realKey = draft
        realKey.signerSHA256 = String(repeating: "a", count: 64)
        XCTAssertThrowsError(try LocalSigningTrial.sign(original: bytes, replacementProfile: renewed, entitlements: entitlements, draft: realKey) { _ in
            XCTFail("real key selector must not run"); return self.ok
        })
        XCTAssertThrowsError(try LocalSigningTrial.sign(original: bytes, replacementProfile: profile, entitlements: entitlements, draft: draft) { _ in
            XCTFail("unbound profile must not run"); return self.ok
        })
        XCTAssertThrowsError(try LocalSigningTrial.sign(original: bytes, replacementProfile: renewed, entitlements: Data("wrong".utf8), draft: draft) { _ in
            XCTFail("unbound entitlements must not run"); return self.ok
        })
        XCTAssertThrowsError(try LocalSigningTrial.sign(original: bytes, replacementProfile: renewed, entitlements: entitlements, draft: draft) { command in
            XCTAssertEqual(command.executable.path, "/usr/bin/codesign")
            XCTAssertEqual(command.arguments.prefix(5), ["--force", "--sign", "-", "--timestamp=none", "--identifier"])
            return self.ok // lies that signing occurred
        })
        XCTAssertThrowsError(try LocalSigningTrial.sign(original: bytes, replacementProfile: renewed, entitlements: entitlements, draft: draft) { command in
            let app = self.app(command)
            try? Data("changed".utf8).write(to: app.appendingPathComponent("resource.txt"))
            return command.run()
        }) { XCTAssertEqual($0 as? LocalSigningTrialProblem, .unsafeTree) }
    }

    // Separate hosted-Mac CI step creates the disposable CA and leaf in a
    // private ephemeral keychain. This test never selects the login keychain.
    func testRealHostedCMSFixture() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["GITHUB_ACTIONS"] == "true", env["RUNNER_ENVIRONMENT"] == "github-hosted",
              let appPath = env["CONTINUUM_CI_CMS_SOURCE_APP"],
              let keychainPath = env["CONTINUUM_CI_CMS_KEYCHAIN"],
              let leafPath = env["CONTINUUM_CI_CMS_CERT"] else {
            throw XCTSkip("disposable hosted CMS identity not provided")
        }
        let app = URL(fileURLWithPath: appPath)
        let leaf = try Data(contentsOf: URL(fileURLWithPath: leafPath))
        var zip = ZipFixture()
        for name in ["Info.plist", "DeviceTrial", "embedded.mobileprovision", "_CodeSignature/CodeResources"] {
            zip.add("Payload/DeviceTrial.app/" + name, try Data(contentsOf: app.appendingPathComponent(name)), method: 0)
        }
        let original = zip.bytes
        let replacementProfile = Data("synthetic replacement profile, NOT Apple authorization".utf8)
        let id = DeviceTrialReportCheck.identifier
        let entitlements = PackageInspectionTests.plist([
            "application-identifier": "FIXTURE." + id,
            "com.apple.developer.team-identifier": "FIXTURE",
            "get-task-allow": true
        ])
        let draft = InstallPlan(kind: .fresh, device: "disposable-hosted-fixture", appIdentifier: id, version: "1.0", build: "1",
            packageSHA256: sha(original), signedSHA256: nil, signerSHA256: sha(leaf), profiles: ["host": sha(replacementProfile)],
            budget: ResourceBudget(), before: nil,
            signingPolicy: SigningPolicy(team: "FIXTURE", applicationIdentifier: "FIXTURE." + id, entitlementsSHA256: sha(entitlements)))
        let result = try LocalSigningTrial.signHostedCMS(original: original, replacementProfile: replacementProfile,
            entitlements: entitlements, draft: draft, keychain: URL(fileURLWithPath: keychainPath), leaf: leaf)
        XCTAssertTrue(result.systemSignerUsed)
        XCTAssertTrue(result.disposableCertificateMatched)
        XCTAssertTrue(result.staticVerification.systemToolUsed)
        XCTAssertFalse(result.staticVerification.identityMatched) // no Apple team identity claim
        XCTAssertFalse(result.installEligible)
        XCTAssertFalse(result.equivalence.installEligible)
        let signedZip = try ZipArchive(data: result.candidate)
        let program = try signedZip.read(try XCTUnwrap(signedZip.entries.first { $0.name == "Payload/DeviceTrial.app/DeviceTrial" }))
        XCTAssertEqual(try CodeSignatureReader.claims(program).kind, .cms)
        XCTAssertEqual(result.equivalence.candidateSHA256, sha(program))
    }
}
