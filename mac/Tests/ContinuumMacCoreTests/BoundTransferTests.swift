import XCTest
@testable import ContinuumMacCore

// In-memory test double. Its returned capability flags model hypothetical
// qualified observations only; they are not evidence from an actual device.
private final class FixtureChannel: BoundDeviceChannel, @unchecked Sendable {
    let binding: TransportBinding
    let clock: Date
    var alternate: TransportBinding?
    var stored = Data()
    var uploads = 0, reads = 0, sends = 0
    var corruptRead: Int?
    var wrongReceipt = false
    var available = true
    var evidence: InstalledCodeEvidence?
    var response: SubmitResult = .accepted
    var onRead: ((Int) -> Void)?
    var onDispatch: (() -> Void)?
    var currentPreviousFingerprint: String?
    init(_ binding: TransportBinding, _ clock: Date) { self.binding = binding; self.clock = clock }
    func observeRoute(for plan: InstallPlan) -> RouteObservation? {
        RouteObservation(binding: alternate ?? binding, observedAt: clock,
                         reachability: available ? .available : .offline,
                         hardwareIdentityVerified: true, uniqueMatch: true, privateAuthenticatedChannel: true,
                         stageReadbackQualified: true, independentInventoryQualified: true, simulated: false)
    }
    func upload(_ bytes: Data, on binding: TransportBinding) throws -> StageReceipt {
        uploads += 1
        XCTAssertEqual(binding, self.binding)
        stored = bytes
        return StageReceipt(binding: wrongReceipt ? TransportBinding(deviceReference: binding.deviceReference,
                            transport: binding.transport, adapter: binding.adapter, routeSession: "other") : binding, token: "opaque")
    }
    func readBack(_ receipt: StageReceipt, on binding: TransportBinding, maximum: Int) throws -> Data {
        reads += 1
        onRead?(reads)
        XCTAssertEqual(receipt.binding, binding)
        XCTAssertEqual(binding, self.binding)
        XCTAssertEqual(maximum, stored.count)
        if reads == corruptRead { var wrong = stored; wrong[0] ^= 1; return wrong }
        return stored
    }
    func dispatch(_ receipt: StageReceipt, on binding: TransportBinding, expectedSHA256: String, expectedPreviousFingerprint: String?) -> SubmitResult {
        if let expectedPreviousFingerprint, currentPreviousFingerprint != expectedPreviousFingerprint {
            return .refused("old identity changed atomically; nothing sent")
        }
        sends += 1
        onDispatch?()
        XCTAssertEqual(binding, self.binding)
        XCTAssertEqual(receipt.binding, binding)
        XCTAssertEqual(SigningIdentityMatcher.digest(stored), expectedSHA256)
        return response
    }
    func installed(appIdentifier: String, on binding: TransportBinding) -> InstalledCodeEvidence? {
        XCTAssertEqual(binding, self.binding)
        return evidence
    }
}

final class BoundTransferTests: XCTestCase {
    private let clock = Date(timeIntervalSince1970: 1900000000)
    private let program = Data("disposable program bytes".utf8)
    private let profile = Data("disposable profile bytes".utf8)

    private func setup(_ transport: DeviceTransport, kind: InstallPlan.Kind = .fresh) -> (Data, InstallPlan, FixtureChannel) {
        let route = TransportBinding(deviceReference: "fixture", transport: transport, adapter: "fixture-channel", routeSession: "session")
        var zip = ZipFixture()
        zip.add("Payload/Example.app/Info.plist", PackageInspectionTests.app(), method: 0)
        zip.add("Payload/Example.app/App", program, method: 0)
        zip.add("Payload/Example.app/embedded.mobileprovision", profile, method: 0)
        let bytes = zip.bytes
        let p = InstallPlan(kind: kind, device: route.deviceReference, appIdentifier: "com.example.app", version: "1.0", build: "7",
                            packageSHA256: String(repeating: "a", count: 64), signedSHA256: SigningIdentityMatcher.digest(bytes),
                            signerSHA256: String(repeating: "b", count: 64), profiles: ["host": SigningIdentityMatcher.digest(profile)],
                            budget: ResourceBudget(), before: kind == .update ? "previous-fixture" : nil, transportBinding: route)
        return (bytes, p, FixtureChannel(route, clock))
    }

    private func adapter(_ bytes: Data, _ p: InstallPlan, _ channel: FixtureChannel) throws -> BoundTransfer {
        let time = clock
        return try BoundTransfer(candidate: bytes, plan: p, channel: channel, now: { time })
    }

    private func observed(_ plan: InstallPlan, independently: Bool = true, signer: String? = nil, age: TimeInterval = 0) -> InstalledCodeEvidence {
        InstalledCodeEvidence(binding: plan.transportBinding!, observedAt: clock.addingTimeInterval(-age),
                              identifier: plan.appIdentifier, version: plan.version, build: plan.build,
                              signerSHA256: signer ?? plan.signerSHA256, executableSHA256: SigningIdentityMatcher.digest(program),
                              profiles: plan.profiles, independentlyRead: independently)
    }

    func testBothRoutesAndUpdateStageReadbackAndDispatchOnlyOnce() throws {
        for transport in [DeviceTransport.usb, .wireless] {
            for kind in [InstallPlan.Kind.fresh, .update] {
                let (bytes, p, channel) = setup(transport, kind: kind)
                let a = try adapter(bytes, p, channel)
                XCTAssertTrue(try a.stageAndVerify(p))
                XCTAssertThrowsError(try a.stageAndVerify(p))
                XCTAssertEqual(a.submitOnce(p), .accepted)
                XCTAssertEqual(a.reconcile(p), .unknown) // acceptance proves nothing
                channel.evidence = observed(p)
                XCTAssertEqual(a.reconcile(p), .matchesPlan)
                XCTAssertEqual(a.submitOnce(p), .unknown("dispatch not repeated"))
                XCTAssertEqual(channel.uploads, 1)
                XCTAssertEqual(channel.reads, 2)
                XCTAssertEqual(channel.sends, 1)
            }
        }
    }

    func testTamperedFirstOrSecondReadbackNeverSends() throws {
        for failedRead in [1, 2] {
            let (bytes, p, channel) = setup(.wireless)
            let a = try adapter(bytes, p, channel)
            channel.corruptRead = failedRead
            if failedRead == 1 { XCTAssertThrowsError(try a.stageAndVerify(p)) }
            else { XCTAssertTrue(try a.stageAndVerify(p)) }
            guard case .refused = a.submitOnce(p) else { return XCTFail("unexpected dispatch") }
            XCTAssertEqual(channel.sends, 0)
        }
    }

    func testRefusesWrongReceiptAndImplicitUSBFallback() throws {
        let (bytes, p, channel) = setup(.wireless)
        let a = try adapter(bytes, p, channel)
        channel.wrongReceipt = true
        XCTAssertThrowsError(try a.stageAndVerify(p))
        XCTAssertEqual(channel.reads, 0)
        XCTAssertEqual(channel.sends, 0)
        let (_, _, second) = setup(.wireless)
        let b = try adapter(bytes, p, second)
        XCTAssertTrue(try b.stageAndVerify(p))
        second.alternate = TransportBinding(deviceReference: p.device, transport: .usb, adapter: second.binding.adapter,
                                            routeSession: second.binding.routeSession)
        guard case .refused = b.submitOnce(p) else { return XCTFail("implicit route substitution") }
        XCTAssertEqual(second.sends, 0)
    }

    func testUnknownSubmitReconcilesWithoutResendingAfterRestart() throws {
        let (bytes, p, channel) = setup(.wireless, kind: .update)
        let a = try adapter(bytes, p, channel)
        channel.response = .unknown("connection lost")
        XCTAssertTrue(try a.stageAndVerify(p))
        XCTAssertEqual(a.submitOnce(p), channel.response)
        channel.available = false
        XCTAssertEqual(a.reconcile(p), .unknown)
        channel.available = true
        let recovered = try adapter(bytes, p, channel)
        channel.evidence = observed(p, independently: false)
        XCTAssertEqual(recovered.reconcile(p), .unknown)
        channel.evidence = observed(p, age: 61)
        XCTAssertEqual(recovered.reconcile(p), .unknown)
        channel.evidence = observed(p, signer: String(repeating: "c", count: 64))
        XCTAssertEqual(recovered.reconcile(p), .different)
        channel.evidence = observed(p)
        XCTAssertEqual(recovered.reconcile(p), .matchesPlan)
        XCTAssertEqual(channel.sends, 1)
    }

    func testWrongCandidateOrDifferentPlanNeverTouchesChannel() throws {
        let (bytes, p, channel) = setup(.usb)
        var wrong = bytes
        wrong[0] ^= 1
        XCTAssertThrowsError(try adapter(wrong, p, channel))
        let a = try adapter(bytes, p, channel)
        var altered = p; altered.version = "2"
        XCTAssertThrowsError(try a.stageAndVerify(altered))
        XCTAssertEqual(a.reconcile(altered), .unknown)
        XCTAssertEqual(channel.uploads, 0)
        XCTAssertEqual(channel.sends, 0)
    }
}

private final class FixtureRefreshEvidence: RefreshEvidenceProviding, @unchecked Sendable {
    var before: RefreshReviewEvidence?
    var after: RefreshFacts?
    init(_ before: RefreshReviewEvidence) { self.before = before }
    func beforeRefresh(_ plan: InstallPlan) -> RefreshReviewEvidence? { before }
    func afterRefresh(_ plan: InstallPlan) -> RefreshFacts? { after }
}

final class RefreshExecutionTests: XCTestCase {
    private struct Trial {
        let bytes: Data
        let plan: InstallPlan
        let channel: FixtureChannel
        let provider: FixtureRefreshEvidence
        let code: InstalledCodeEvidence
        let replacement: RefreshFacts
        let clock: Date
    }

    private func trial(_ transport: DeviceTransport = .wireless) throws -> Trial {
        let clock = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let route = TransportBinding(deviceReference: "fixture", transport: transport, adapter: "fixture-channel", routeSession: "session")
        let channel = FixtureChannel(route, clock)
        let program = Data("signed program fixture".utf8)
        let profile = Data("renewed profile fixture".utf8)
        let programHash = SigningIdentityMatcher.digest(program)
        let profileHash = SigningIdentityMatcher.digest(profile)
        let identity = RefreshIdentity(device: route.deviceReference, appIdentifier: "com.example.app", version: "1.0", build: "7",
                         signerSHA256: String(repeating: "a", count: 64), entitlementPolicySHA256: String(repeating: "b", count: 64),
                         unsignedArtifactSHA256: String(repeating: "c", count: 64))
        let sentinel = String(repeating: "d", count: 64)
        func facts(_ hours: Double, profile: String, program: String, sentinel: String?) -> RefreshFacts {
            RefreshFacts(state: RefreshState(identity: identity, roles: ["host"],
                profilesExpire: ["host": clock.addingTimeInterval(hours * 3600)],
                certificateExpires: clock.addingTimeInterval(200 * 3600), observedAt: clock,
                inventoryComplete: true, unresolvedOperation: false),
                profileSHA256: ["host": profile], executableSHA256: program, sentinelSHA256: sentinel)
        }
        let old = facts(20, profile: String(repeating: "e", count: 64), program: String(repeating: "f", count: 64), sentinel: sentinel)
        let proposed = facts(100, profile: profileHash, program: programHash, sentinel: nil)
        let replacement = facts(100, profile: profileHash, program: programHash, sentinel: sentinel)
        let backup = RefreshBackupEvidence(previousFingerprint: try XCTUnwrap(old.fingerprint),
                                           backupSHA256: String(repeating: "1", count: 64), sentinelSHA256: sentinel, verifiedReadback: true)
        let provider = FixtureRefreshEvidence(RefreshReviewEvidence(installed: old, candidate: proposed, backup: backup))
        var zip = ZipFixture()
        zip.add("Payload/Example.app/Info.plist", PackageInspectionTests.app(), method: 0)
        zip.add("Payload/Example.app/App", program, method: 0)
        zip.add("Payload/Example.app/embedded.mobileprovision", profile, method: 0)
        let bytes = zip.bytes
        let draft = InstallPlan(kind: .update, device: identity.device, appIdentifier: identity.appIdentifier,
            version: identity.version, build: identity.build, packageSHA256: identity.unsignedArtifactSHA256,
            signedSHA256: SigningIdentityMatcher.digest(bytes), signerSHA256: identity.signerSHA256, profiles: ["host": profileHash],
            budget: ResourceBudget(), before: nil,
            signingPolicy: SigningPolicy(team: "FIXTURE", applicationIdentifier: "FIXTURE.com.example.app",
                                         entitlementsSHA256: identity.entitlementPolicySHA256), transportBinding: route)
        let plan = try RefreshExecutionGate.prepare(draft: draft, evidence: try XCTUnwrap(provider.before),
                       observation: try XCTUnwrap(channel.observeRoute(for: draft)), now: clock)
        channel.currentPreviousFingerprint = plan.refreshBinding?.previousFingerprint
        let code = InstalledCodeEvidence(binding: route, observedAt: clock, identifier: identity.appIdentifier,
            version: identity.version, build: identity.build, signerSHA256: identity.signerSHA256,
            executableSHA256: programHash, profiles: plan.profiles, independentlyRead: true)
        return Trial(bytes: bytes, plan: plan, channel: channel, provider: provider, code: code,
                     replacement: replacement, clock: clock)
    }

    private func adapter(_ t: Trial) throws -> RefreshExecutionAdapter {
        let clock = t.clock
        return try RefreshExecutionAdapter(candidate: t.bytes, plan: t.plan, channel: t.channel,
                                           evidence: t.provider, now: { clock })
    }

    private func journal() throws -> OperationJournal {
        try OperationJournal(folder: FileManager.default.temporaryDirectory.appendingPathComponent("refresh-" + UUID().uuidString))
    }

    private func reviewed(_ c: OperationCoordinator, _ plan: InstallPlan) throws -> OperationRecord {
        var record = try c.begin(plan)
        try c.review(&record)
        try c.authorize(&record, digest: plan.digest)
        return record
    }

    func testRefreshBothRoutesRequiresDurableConsentAndReconcilesData() throws {
        for route in [DeviceTransport.usb, .wireless] {
            let t = try trial(route), j = try journal()
            defer { try? FileManager.default.removeItem(at: j.folder) }
            let c = OperationCoordinator(journal: j, adapter: try adapter(t))
            var r = try reviewed(c, t.plan)
            let id = r.id
            t.channel.onDispatch = {
                XCTAssertEqual(try? j.read(id).get().state, .dispatchRecorded)
                t.channel.evidence = t.code
                t.provider.after = t.replacement
            }
            defer { t.channel.onDispatch = nil }
            XCTAssertEqual(try c.run(&r), .corroborated)
            XCTAssertEqual(t.channel.sends, 1)
            XCTAssertEqual(t.channel.reads, 2)
            XCTAssertEqual(try j.read(r.id).get(), r)
            XCTAssertTrue(j.open.isEmpty)
            XCTAssertThrowsError(try c.run(&r))
            XCTAssertEqual(t.channel.sends, 1)
        }
    }

    func testChangedBackupBeforeConsentUseNeverUploads() throws {
        let t = try trial(), j = try journal()
        defer { try? FileManager.default.removeItem(at: j.folder) }
        let c = OperationCoordinator(journal: j, adapter: try adapter(t))
        var r = try reviewed(c, t.plan)
        let prior = try XCTUnwrap(t.provider.before)
        let other = RefreshBackupEvidence(previousFingerprint: prior.backup.previousFingerprint,
                         backupSHA256: String(repeating: "2", count: 64), sentinelSHA256: prior.backup.sentinelSHA256,
                         verifiedReadback: true)
        t.provider.before = RefreshReviewEvidence(installed: prior.installed, candidate: prior.candidate, backup: other)
        XCTAssertThrowsError(try c.run(&r)) { XCTAssertEqual($0 as? OperationError, .refreshNotReady) }
        XCTAssertFalse(r.consentUsed)
        XCTAssertEqual(t.channel.uploads, 0)
        XCTAssertEqual(t.channel.sends, 0)
    }

    func testSecondReadbackChangesPreflightAndAtomicPriorIdentityAreBlocked() throws {
        for changeEvidence in [true, false] {
            let t = try trial(), j = try journal()
            defer { try? FileManager.default.removeItem(at: j.folder) }
            let c = OperationCoordinator(journal: j, adapter: try adapter(t))
            var r = try reviewed(c, t.plan)
            t.channel.onRead = { n in
                guard n == 2 else { return }
                if changeEvidence { t.provider.before = nil }
                else { t.channel.currentPreviousFingerprint = "changed" }
            }
            defer { t.channel.onRead = nil }
            XCTAssertEqual(try c.run(&r), .refused)
            XCTAssertEqual(t.channel.sends, 0)
        }
    }

    func testInterruptedRefreshWillNotResendAndNeedsDataSentinel() throws {
        let t = try trial(), j = try journal()
        defer { try? FileManager.default.removeItem(at: j.folder) }
        let c = OperationCoordinator(journal: j, adapter: try adapter(t))
        var r = try reviewed(c, t.plan)
        t.channel.response = .unknown("fixture disconnected")
        XCTAssertEqual(try c.run(&r), .awaitingEvidence)
        XCTAssertEqual(t.channel.sends, 1)
        let reopened = try OperationJournal(folder: j.folder)
        let recovery = OperationCoordinator(journal: reopened, adapter: try adapter(t))
        var loaded = try reopened.read(r.id).get()
        t.channel.evidence = t.code
        t.provider.before = nil // old app was replaced; do not demand old state for recovery
        XCTAssertEqual(try recovery.settle(&loaded), .awaitingEvidence)
        let after = t.replacement
        t.provider.after = RefreshFacts(state: after.state, profileSHA256: after.profileSHA256,
                                       executableSHA256: after.executableSHA256, sentinelSHA256: String(repeating: "0", count: 64))
        XCTAssertEqual(try recovery.settle(&loaded), .unresolved)
        XCTAssertEqual(reopened.open.count, 1)
        t.provider.after = after
        XCTAssertEqual(try recovery.settle(&loaded), .corroborated)
        XCTAssertTrue(reopened.open.isEmpty)
        XCTAssertEqual(t.channel.sends, 1)
    }

    func testOrdinaryAdapterCannotRunRefreshPlan() throws {
        let t = try trial(), j = try journal()
        defer { try? FileManager.default.removeItem(at: j.folder) }
        let raw = try BoundTransfer(candidate: t.bytes, plan: t.plan, channel: t.channel)
        let c = OperationCoordinator(journal: j, adapter: raw)
        var r = try reviewed(c, t.plan)
        XCTAssertThrowsError(try c.run(&r)) { XCTAssertEqual($0 as? OperationError, .refreshNotReady) }
        XCTAssertEqual(t.channel.uploads, 0)
        XCTAssertEqual(t.channel.sends, 0)
    }
}
