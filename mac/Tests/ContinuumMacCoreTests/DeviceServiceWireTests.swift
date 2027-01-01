import XCTest
@testable import ContinuumMacCore

// In-memory endpoint understanding actual AFC and installation_proxy frames.
// No sockets, pair records, host tools, protected device or network.
private final class WireFixture: DeviceWireSessionProvider, @unchecked Sendable {
    let binding: TransportBinding
    var files: [String: Data] = [:]
    var reserved: Set<String> = []
    var operations: [UInt64] = []
    var requests = 0
    var evidence: InstalledCodeEvidence?
    var response: [String: Any] = ["Status": "Complete"]
    var loseReply = false
    var corruptSequence = false
    var tamperAtPermit = false
    var previousFingerprint: String?
    var changePriorAtPermit = false
    var onInstall: (() -> Void)?
    init(_ binding: TransportBinding) { self.binding = binding }
    func observeRoute(for plan: InstallPlan) -> RouteObservation? {
        RouteObservation(binding: binding, observedAt: Date(), reachability: .available,
                         hardwareIdentityVerified: true, uniqueMatch: true, privateAuthenticatedChannel: true,
                         stageReadbackQualified: true, independentInventoryQualified: true, simulated: false)
    }
    func reserve(_ receipt: StageReceipt) throws {
        guard receipt.binding == binding, reserved.insert(try DeviceStagePath.path(receipt)).inserted else {
            throw MobileWireProblem.sessionChanged
        }
    }
    func openAFC(on binding: TransportBinding) throws -> any DeviceServiceStream {
        guard binding == self.binding else { throw MobileWireProblem.sessionChanged }
        return AFCFixtureStream(self)
    }
    func withDispatchPermit(_ receipt: StageReceipt, expectedSHA256: String, previousFingerprint: String?,
                            _ send: (any DeviceServiceStream) -> SubmitResult) -> SubmitResult {
        guard receipt.binding == binding, let path = try? DeviceStagePath.path(receipt), reserved.contains(path) else {
            return .refused("invalid fixture receipt")
        }
        if tamperAtPermit { files[path] = Data("changed in final gap".utf8) }
        if changePriorAtPermit { self.previousFingerprint = "changed at final permit" }
        guard let bytes = files[path], SigningIdentityMatcher.digest(bytes) == expectedSHA256,
              previousFingerprint == self.previousFingerprint else {
            return .refused("fixture atomic dispatch condition changed")
        }
        return send(ProxyFixtureStream(self, path: path))
    }
    func readInstalled(appIdentifier: String, on binding: TransportBinding) -> InstalledCodeEvidence? {
        guard binding == self.binding else { return nil }
        return evidence
    }
}

private func le64(_ data: Data, _ offset: Int) -> UInt64 {
    UInt64(data.u32(offset)) | UInt64(data.u32(offset + 4)) << 32
}
private func packed(_ n: UInt64) -> Data { withUnsafeBytes(of: n.littleEndian) { Data($0) } }

private final class AFCFixtureStream: DeviceServiceStream {
    let fixture: WireFixture
    var reply = Data()
    var opened: String?
    var cursor = 0
    init(_ fixture: WireFixture) { self.fixture = fixture }
    func close() {}
    func send(_ bytes: Data, until: Date) throws {
        guard bytes.count >= 40, bytes.prefix(8) == AFCStageWire.magic,
              le64(bytes, 8) == UInt64(bytes.count), le64(bytes, 16) >= 40, le64(bytes, 16) <= UInt64(bytes.count)
        else { throw MobileWireProblem.malformed }
        let seq = le64(bytes, 24), op = le64(bytes, 32), header = Int(le64(bytes, 16))
        fixture.operations.append(op)
        let args = bytes.subdata(in: 40..<header)
        let body = bytes.subdata(in: header..<bytes.count)
        var result = packed(0), responseOp: UInt64 = 1
        switch op {
        case 3:
            XCTAssertEqual(String(data: args.dropLast(), encoding: .utf8), DeviceStagePath.directory)
            responseOp = 2
            let names = fixture.files.keys.map { String($0.split(separator: "/").last ?? "") }.sorted()
            result = Data((names.isEmpty ? "" : names.joined(separator: "\0") + "\0").utf8)
        case 0x0D:
            guard args.count >= 9, let path = String(data: args.dropFirst(8).dropLast(), encoding: .utf8),
                  fixture.reserved.contains(path) else { throw MobileWireProblem.invalidPath }
            let mode = le64(args, 0)
            if mode == 3 { fixture.files[path] = Data() }
            else if mode != 1 || fixture.files[path] == nil { throw MobileWireProblem.refused }
            opened = path; cursor = 0
            result = packed(1); responseOp = 0x0E
        case 0x10:
            guard let opened, le64(args, 0) == 1 else { throw MobileWireProblem.malformed }
            fixture.files[opened, default: Data()].append(body)
        case 0x0F:
            guard let opened, let file = fixture.files[opened], le64(args, 0) == 1 else { throw MobileWireProblem.malformed }
            let wanted = Int(le64(args, 8)), end = min(file.count, cursor + wanted)
            result = file.subdata(in: cursor..<end); cursor = end; responseOp = 2
        case 0x14:
            guard le64(args, 0) == 1, opened != nil else { throw MobileWireProblem.malformed }
            opened = nil
        default:
            XCTFail("unexpected AFC opcode"); throw MobileWireProblem.malformed
        }
        let sequence = fixture.corruptSequence ? seq + 1 : seq
        let size = UInt64(40 + result.count)
        reply = AFCStageWire.magic
        for n in [size, size, sequence, responseOp] { reply.append(packed(n)) }
        reply.append(result)
    }
    func receive(exactly length: Int, until: Date) throws -> Data {
        guard length <= reply.count else { throw MobileWireProblem.malformed }
        let part = Data(reply.prefix(length)); reply.removeFirst(length); return part
    }
}

private final class ProxyFixtureStream: DeviceServiceStream {
    let fixture: WireFixture
    let path: String
    var reply = Data()
    init(_ fixture: WireFixture, path: String) { self.fixture = fixture; self.path = path }
    func close() {}
    func send(_ bytes: Data, until: Date) throws {
        guard bytes.count > 4 else { throw MobileWireProblem.malformed }
        let length = bytes.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard Int(length) == bytes.count - 4,
              let request = try PropertyListSerialization.propertyList(from: Data(bytes.dropFirst(4)), format: nil) as? [String: Any],
              Set(request.keys) == ["Command", "ClientOptions", "PackagePath"], request["Command"] as? String == "Install",
              request["PackagePath"] as? String == path,
              request["ClientOptions"] as? [String: String] == ["PackageType": "Developer"]
        else { throw MobileWireProblem.malformed }
        fixture.requests += 1
        fixture.onInstall?()
        reply = try InstallProxyWire.frame(fixture.response)
    }
    func receive(exactly length: Int, until: Date) throws -> Data {
        guard !fixture.loseReply, length <= reply.count else { throw MobileWireProblem.malformed }
        let part = Data(reply.prefix(length)); reply.removeFirst(length); return part
    }
}

final class DeviceServiceWireTests: XCTestCase {
    private let program = Data("disposable program".utf8)
    private let profile = Data("disposable profile".utf8)
    private func trial(_ route: DeviceTransport) -> (Data, InstallPlan, WireFixture) {
        let binding = TransportBinding(deviceReference: "fixture", transport: route, adapter: "fixture-wire", routeSession: "one-session")
        var zip = ZipFixture()
        zip.add("Payload/Example.app/Info.plist", PackageInspectionTests.app(), method: 0)
        zip.add("Payload/Example.app/App", program, method: 0)
        zip.add("Payload/Example.app/embedded.mobileprovision", profile, method: 0)
        // >1 MiB stored file exercises chunked write and >256 KiB reads.
        zip.add("Payload/Example.app/resource.txt", Data(repeating: 0x41, count: 1_100_000), method: 0)
        let bytes = zip.bytes
        let plan = InstallPlan(kind: .fresh, device: binding.deviceReference, appIdentifier: "com.example.app", version: "1.0", build: "7",
                               packageSHA256: String(repeating: "a", count: 64), signedSHA256: SigningIdentityMatcher.digest(bytes),
                               signerSHA256: String(repeating: "b", count: 64), profiles: ["host": SigningIdentityMatcher.digest(profile)],
                               budget: ResourceBudget(), before: nil, transportBinding: binding)
        return (bytes, plan, WireFixture(binding))
    }
    func testBothRoutesUseExactFramedUploadReadbackAndOneInstallRequest() throws {
        for route in [DeviceTransport.usb, .wireless] {
            let (bytes, plan, fixture) = trial(route)
            let transfer = try BoundTransfer(candidate: bytes, plan: plan, channel: WireBoundChannel(provider: fixture))
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wire-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let coordinator = OperationCoordinator(journal: try OperationJournal(folder: folder), adapter: transfer)
            var record = try coordinator.begin(plan)
            try coordinator.review(&record)
            try coordinator.authorize(&record, digest: plan.digest)
            XCTAssertEqual(try coordinator.run(&record), .awaitingEvidence)
            XCTAssertEqual(fixture.requests, 1)
            XCTAssertEqual(fixture.operations.filter { $0 == 0x10 }.count, 2)
            XCTAssertGreaterThan(fixture.operations.filter { $0 == 0x0F }.count, 8)
            XCTAssertEqual(fixture.files.values.first, bytes)
            fixture.evidence = InstalledCodeEvidence(binding: fixture.binding, observedAt: Date(), identifier: plan.appIdentifier,
                                      version: plan.version, build: plan.build, signerSHA256: plan.signerSHA256,
                                      executableSHA256: SigningIdentityMatcher.digest(program), profiles: plan.profiles, independentlyRead: true)
            XCTAssertEqual(try coordinator.settle(&record), .corroborated)
            XCTAssertThrowsError(try coordinator.run(&record))
            XCTAssertEqual(fixture.requests, 1)
        }
    }
    func testFinalGapTamperingAndWrongPriorNeverSend() throws {
        let (bytes, plan, fixture) = trial(.wireless)
        let channel = WireBoundChannel(provider: fixture)
        let receipt = try channel.upload(bytes, on: fixture.binding)
        XCTAssertEqual(try channel.readBack(receipt, on: fixture.binding, maximum: bytes.count), bytes)
        guard case .refused = channel.dispatch(receipt, on: fixture.binding, expectedSHA256: plan.signedSHA256!, expectedPreviousFingerprint: "old") else {
            return XCTFail("must reject wrong previous identity")
        }
        fixture.previousFingerprint = "unexpected installed state"
        guard case .refused = channel.dispatch(receipt, on: fixture.binding, expectedSHA256: plan.signedSHA256!, expectedPreviousFingerprint: nil) else {
            return XCTFail("fresh dispatch must not overwrite a known prior app")
        }
        fixture.previousFingerprint = nil
        fixture.tamperAtPermit = true
        guard case .refused = channel.dispatch(receipt, on: fixture.binding, expectedSHA256: plan.signedSHA256!, expectedPreviousFingerprint: nil) else {
            return XCTFail("must reject changes at permit")
        }
        XCTAssertEqual(fixture.requests, 0)
    }
    func testMalformedAFCSequenceOrReadBoundFailsBeforeSend() throws {
        let (bytes, _, fixture) = trial(.usb)
        let channel = WireBoundChannel(provider: fixture)
        fixture.corruptSequence = true
        XCTAssertThrowsError(try channel.upload(bytes, on: fixture.binding))
        fixture.corruptSequence = false
        let receipt = try channel.upload(bytes, on: fixture.binding)
        XCTAssertThrowsError(try channel.readBack(receipt, on: fixture.binding, maximum: bytes.count - 1))
        XCTAssertEqual(fixture.requests, 0)
    }
    func testLostReplyAndDeviceErrorDoNotClaimRefusalOrResend() throws {
        for lost in [true, false] {
            let (bytes, plan, fixture) = trial(.wireless)
            fixture.loseReply = lost
            if !lost { fixture.response = ["Error": "fixture error"] }
            let transfer = try BoundTransfer(candidate: bytes, plan: plan, channel: WireBoundChannel(provider: fixture))
            XCTAssertTrue(try transfer.stageAndVerify(plan))
            guard case .unknown = transfer.submitOnce(plan) else { return XCTFail("post-dispatch result must remain unknown") }
            XCTAssertEqual(transfer.submitOnce(plan), .unknown("dispatch not repeated"))
            XCTAssertEqual(fixture.requests, 1)
            XCTAssertEqual(transfer.reconcile(plan), .unknown)
        }
    }
}

private final class WireRefreshEvidence: RefreshEvidenceProviding, @unchecked Sendable {
    var before: RefreshReviewEvidence?
    var after: RefreshFacts?
    init(_ before: RefreshReviewEvidence) { self.before = before }
    func beforeRefresh(_ plan: InstallPlan) -> RefreshReviewEvidence? { before }
    func afterRefresh(_ plan: InstallPlan) -> RefreshFacts? { after }
}

final class WireRefreshTests: XCTestCase {
    private struct Rehearsal {
        let bytes: Data
        let plan: InstallPlan
        let fixture: WireFixture
        let evidence: WireRefreshEvidence
        let newFacts: RefreshFacts
        let code: InstalledCodeEvidence
    }

    private func setup(_ route: DeviceTransport) throws -> Rehearsal {
        let clock = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let binding = TransportBinding(deviceReference: "fixture", transport: route,
                                       adapter: "fixture-wire", routeSession: "one-session")
        let fixture = WireFixture(binding)
        let program = Data("same original app, renewed code signature fixture".utf8)
        let profile = Data("renewed disposable profile".utf8)
        let hash = SigningIdentityMatcher.digest(program)
        let profileHash = SigningIdentityMatcher.digest(profile)
        let identity = RefreshIdentity(device: binding.deviceReference, appIdentifier: "com.example.app",
            version: "1.0", build: "7", signerSHA256: String(repeating: "a", count: 64),
            entitlementPolicySHA256: String(repeating: "b", count: 64),
            unsignedArtifactSHA256: String(repeating: "c", count: 64))
        let sentinel = String(repeating: "d", count: 64)
        func facts(hours: Double, profile: String, executable: String, sentinel: String?) -> RefreshFacts {
            RefreshFacts(state: RefreshState(identity: identity, roles: ["host"],
                profilesExpire: ["host": clock.addingTimeInterval(hours * 3600)],
                certificateExpires: clock.addingTimeInterval(200 * 3600), observedAt: clock,
                inventoryComplete: true, unresolvedOperation: false),
                profileSHA256: ["host": profile], executableSHA256: executable, sentinelSHA256: sentinel)
        }
        let old = facts(hours: 20, profile: String(repeating: "e", count: 64),
                        executable: String(repeating: "f", count: 64), sentinel: sentinel)
        let proposed = facts(hours: 100, profile: profileHash, executable: hash, sentinel: nil)
        let renewed = facts(hours: 100, profile: profileHash, executable: hash, sentinel: sentinel)
        let backup = RefreshBackupEvidence(previousFingerprint: try XCTUnwrap(old.fingerprint),
                            backupSHA256: String(repeating: "1", count: 64),
                            sentinelSHA256: sentinel, verifiedReadback: true)
        let review = RefreshReviewEvidence(installed: old, candidate: proposed, backup: backup)
        var zip = ZipFixture()
        zip.add("Payload/Example.app/Info.plist", PackageInspectionTests.app(), method: 0)
        zip.add("Payload/Example.app/App", program, method: 0)
        zip.add("Payload/Example.app/embedded.mobileprovision", profile, method: 0)
        let bytes = zip.bytes
        let draft = InstallPlan(kind: .update, device: identity.device, appIdentifier: identity.appIdentifier,
            version: identity.version, build: identity.build, packageSHA256: identity.unsignedArtifactSHA256,
            signedSHA256: SigningIdentityMatcher.digest(bytes), signerSHA256: identity.signerSHA256,
            profiles: ["host": profileHash], budget: ResourceBudget(), before: nil,
            signingPolicy: SigningPolicy(team: "FIXTURE", applicationIdentifier: "FIXTURE.com.example.app",
                entitlementsSHA256: identity.entitlementPolicySHA256), transportBinding: binding)
        let plan = try RefreshExecutionGate.prepare(draft: draft, evidence: review,
            observation: try XCTUnwrap(fixture.observeRoute(for: draft)), now: Date())
        fixture.previousFingerprint = try XCTUnwrap(plan.refreshBinding).previousFingerprint
        let code = InstalledCodeEvidence(binding: binding, observedAt: clock, identifier: identity.appIdentifier,
            version: identity.version, build: identity.build, signerSHA256: identity.signerSHA256,
            executableSHA256: hash, profiles: plan.profiles, independentlyRead: true)
        return Rehearsal(bytes: bytes, plan: plan, fixture: fixture, evidence: WireRefreshEvidence(review),
                         newFacts: renewed, code: code)
    }

    private func adapter(_ t: Rehearsal) throws -> RefreshExecutionAdapter {
        try RefreshExecutionAdapter(candidate: t.bytes, plan: t.plan, channel: WireBoundChannel(provider: t.fixture),
                                    evidence: t.evidence)
    }

    private func reviewed(_ c: OperationCoordinator, _ plan: InstallPlan) throws -> OperationRecord {
        var record = try c.begin(plan)
        try c.review(&record)
        try c.authorize(&record, digest: plan.digest)
        return record
    }

    func testInPlaceRefreshAcrossBothFramedRoutesWithDurableConsent() throws {
        for route in [DeviceTransport.usb, .wireless] {
            let t = try setup(route)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wire-refresh-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let j = try OperationJournal(folder: folder), c = OperationCoordinator(journal: j, adapter: try adapter(t))
            var r = try reviewed(c, t.plan)
            let id = r.id
            t.fixture.onInstall = {
                XCTAssertEqual(try? j.read(id).get().state, .dispatchRecorded)
                t.fixture.evidence = t.code
                t.evidence.after = t.newFacts
            }
            defer { t.fixture.onInstall = nil }
            XCTAssertEqual(try c.run(&r), .corroborated)
            XCTAssertEqual(t.fixture.requests, 1)
            XCTAssertEqual(t.fixture.files.values.first, t.bytes)
            XCTAssertTrue(j.open.isEmpty)
            XCTAssertThrowsError(try c.run(&r))
            XCTAssertEqual(t.fixture.requests, 1)
        }
    }

    func testPriorIdentityChangedAtWirePermitCannotRefresh() throws {
        let t = try setup(.wireless)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wire-refresh-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = OperationCoordinator(journal: try OperationJournal(folder: folder), adapter: try adapter(t))
        var r = try reviewed(c, t.plan)
        t.fixture.changePriorAtPermit = true
        XCTAssertEqual(try c.run(&r), .refused)
        XCTAssertEqual(t.fixture.requests, 0)
        XCTAssertEqual(t.fixture.files.values.first, t.bytes)
    }

    func testLostWireReplyRequiresFreshCodeExpiryAndDataProofAfterRestart() throws {
        let t = try setup(.wireless)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wire-refresh-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let j = try OperationJournal(folder: folder), c = OperationCoordinator(journal: j, adapter: try adapter(t))
        var r = try reviewed(c, t.plan)
        t.fixture.loseReply = true
        XCTAssertEqual(try c.run(&r), .awaitingEvidence)
        XCTAssertEqual(t.fixture.requests, 1)
        let reopened = try OperationJournal(folder: folder)
        let recovery = OperationCoordinator(journal: reopened, adapter: try adapter(t))
        var loaded = try reopened.read(r.id).get()
        t.evidence.before = nil
        t.fixture.evidence = t.code
        XCTAssertEqual(try recovery.settle(&loaded), .awaitingEvidence)
        let after = t.newFacts
        t.evidence.after = RefreshFacts(state: after.state, profileSHA256: after.profileSHA256,
            executableSHA256: after.executableSHA256, sentinelSHA256: String(repeating: "0", count: 64))
        XCTAssertEqual(try recovery.settle(&loaded), .unresolved)
        t.evidence.after = after
        XCTAssertEqual(try recovery.settle(&loaded), .corroborated)
        XCTAssertEqual(t.fixture.requests, 1)
        XCTAssertTrue(reopened.open.isEmpty)
    }
}
