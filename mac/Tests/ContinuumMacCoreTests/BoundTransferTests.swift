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
        XCTAssertEqual(receipt.binding, binding)
        XCTAssertEqual(binding, self.binding)
        XCTAssertEqual(maximum, stored.count)
        if reads == corruptRead { var wrong = stored; wrong[0] ^= 1; return wrong }
        return stored
    }
    func dispatch(_ receipt: StageReceipt, on binding: TransportBinding, expectedSHA256: String) -> SubmitResult {
        sends += 1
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
