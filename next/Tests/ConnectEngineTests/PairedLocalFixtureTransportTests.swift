@testable import ConnectEngine
import ContinuumCore
import Foundation
import XCTest

private actor LocalSessionDouble: LocalPairedSessionFactory, LocalPairedSession {
    var peer: DeviceRecord.ID
    var target: LocalFixtureTarget
    var interrupt = false
    var mutateOnLookup: URL?
    private(set) var opens = 0
    private(set) var lookups = 0
    private(set) var closes = 0
    private(set) var replacements = 0

    init(target: LocalFixtureTarget) {
        self.target = target
        self.peer = target.device
    }

    func open(selectedDevice: DeviceRecord.ID) async throws -> any LocalPairedSession { opens += 1; return self }
    func authenticatedDevice() async throws -> DeviceRecord.ID { peer }
    func lookupFixture(identifier: String) async throws -> LocalFixtureTarget {
        lookups += 1
        if let file = mutateOnLookup { try Data("changed during lookup".utf8).write(to: file) }
        return target
    }
    func replaceFixture(app: URL, identifier: String) async throws {
        replacements += 1
        if interrupt { throw EngineError(.connect, .interrupted, "inert interruption") }
    }
    func close() async { closes += 1 }
    func changePeer(_ peer: DeviceRecord.ID) { self.peer = peer }
    func setInterrupted() { interrupt = true }
    func changeFileOnLookup(_ file: URL) { mutateOnLookup = file }
}

final class PairedLocalFixtureTransportTests: XCTestCase {
    private let device = DeviceRecord.ID("inert-udid")
    private let identifier = LocalFixtureTrial.originalIdentifier + ".TEAM"

    private func target() -> LocalFixtureTarget {
        .init(device: device, identifier: identifier, version: LocalFixtureTrial.bootstrapVersion, build: LocalFixtureTrial.bootstrapBuild)
    }

    private func stage() throws -> (URL, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let app = root.appendingPathComponent("Sentinel.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try Data("inert bytes".utf8).write(to: app.appendingPathComponent("fixture"))
        return (root, app)
    }

    func testWrongPeerNeverReachesLookup() async throws {
        let (root, _) = try stage()
        defer { try? FileManager.default.removeItem(at: root) }
        let mock = LocalSessionDouble(target: target())
        await mock.changePeer(.init("different"))
        let transport = PairedLocalFixtureTransport(factory: mock, staging: root)
        do { _ = try await transport.probe(device: device, identifier: identifier); XCTFail("Wrong peer accepted") }
        catch { }
        let lookups = await mock.lookups
        let closes = await mock.closes
        XCTAssertEqual(lookups, 0)
        XCTAssertEqual(closes, 1)
    }

    func testChangedPeerAtDispatchConsumesAttempt() async throws {
        let (root, app) = try stage()
        defer { try? FileManager.default.removeItem(at: root) }
        let mock = LocalSessionDouble(target: target())
        let transport = PairedLocalFixtureTransport(factory: mock, staging: root)
        let observed = try await transport.probe(device: device, identifier: identifier)
        let expected = try LocalBundleFingerprint.read(app: app, in: root)
        await mock.changePeer(.init("different"))
        do { try await transport.dispatch(app: app, target: observed, expectedFingerprint: expected); XCTFail("Wrong peer accepted at dispatch") }
        catch { }
        await mock.changePeer(device)
        do { try await transport.dispatch(app: app, target: observed, expectedFingerprint: expected); XCTFail("Retried") }
        catch { }
        let replacements = await mock.replacements
        let opens = await mock.opens
        let closes = await mock.closes
        XCTAssertEqual(replacements, 0)
        XCTAssertEqual(opens, 2)
        XCTAssertEqual(closes, 2)
    }

    func testUncertainReplacementNeverRetriedButProbeStillWorks() async throws {
        let (root, app) = try stage()
        defer { try? FileManager.default.removeItem(at: root) }
        let mock = LocalSessionDouble(target: target())
        let transport = PairedLocalFixtureTransport(factory: mock, staging: root)
        let observed = try await transport.probe(device: device, identifier: identifier)
        let expected = try LocalBundleFingerprint.read(app: app, in: root)
        await mock.setInterrupted()
        do { try await transport.dispatch(app: app, target: observed, expectedFingerprint: expected); XCTFail("Uncertain replacement returned success") }
        catch { }
        do { try await transport.dispatch(app: app, target: observed, expectedFingerprint: expected); XCTFail("Retried") }
        catch { }
        _ = try await transport.probe(device: device, identifier: identifier)
        let replacements = await mock.replacements
        let closes = await mock.closes
        XCTAssertEqual(replacements, 1)
        XCTAssertEqual(closes, 3)
    }

    func testChangedBytesBeforeOpeningSessionRefused() async throws {
        let (root, app) = try stage()
        defer { try? FileManager.default.removeItem(at: root) }
        let mock = LocalSessionDouble(target: target())
        let transport = PairedLocalFixtureTransport(factory: mock, staging: root)
        let expected = try LocalBundleFingerprint.read(app: app, in: root)
        try Data("different approved bytes".utf8).write(to: app.appendingPathComponent("fixture"))
        do {
            try await transport.dispatch(app: app, target: target(), expectedFingerprint: expected)
            XCTFail("Different bundle accepted")
        } catch { }
        let opened = await mock.opens
        let replacements = await mock.replacements
        XCTAssertEqual(opened, 0)
        XCTAssertEqual(replacements, 0)
    }

    func testChangedBytesDuringLookupRefusedAndAttemptConsumed() async throws {
        let (root, app) = try stage()
        defer { try? FileManager.default.removeItem(at: root) }
        let mock = LocalSessionDouble(target: target())
        let transport = PairedLocalFixtureTransport(factory: mock, staging: root)
        let expected = try LocalBundleFingerprint.read(app: app, in: root)
        await mock.changeFileOnLookup(app.appendingPathComponent("fixture"))
        do {
            try await transport.dispatch(app: app, target: target(), expectedFingerprint: expected)
            XCTFail("Changed bundle accepted after authenticated lookup")
        } catch { }
        let changed = try LocalBundleFingerprint.read(app: app, in: root)
        do {
            try await transport.dispatch(app: app, target: target(), expectedFingerprint: changed)
            XCTFail("Reserved dispatch retried")
        } catch { }
        let opened = await mock.opens
        let closed = await mock.closes
        let replacements = await mock.replacements
        XCTAssertEqual(opened, 1)
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(replacements, 0)
    }

    func testCancelledDispatchNeverOpensSession() async throws {
        let (root, app) = try stage()
        defer { try? FileManager.default.removeItem(at: root) }
        let mock = LocalSessionDouble(target: target())
        let transport = PairedLocalFixtureTransport(factory: mock, staging: root)
        let expected = try LocalBundleFingerprint.read(app: app, in: root)
        let selected = target()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await transport.dispatch(app: app, target: selected, expectedFingerprint: expected)
        }
        do { try await task.value; XCTFail("Cancelled dispatch accepted") } catch { }
        let opened = await mock.opens
        let replacements = await mock.replacements
        XCTAssertEqual(opened, 0)
        XCTAssertEqual(replacements, 0)
    }

    func testEvidenceMatchesCurrentFixtureAndRefusesLinks() async throws {
        let (root, _) = try stage()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sentinel-evidence.json")
        let evidence = LocalFixtureEvidence(identifier: identifier, version: LocalFixtureTrial.bootstrapVersion,
            build: LocalFixtureTrial.bootstrapBuild, executableSHA256: String(repeating: "a", count: 64),
            profileSHA256: String(repeating: "b", count: 64), token: UUID().uuidString, opens: 3)
        let reader = LocalSentinelEvidenceReader(documents: root, identifier: identifier,
            version: evidence.version, build: evidence.build)
        try JSONEncoder().encode(evidence).write(to: file)
        let actual = try await reader.read()
        XCTAssertEqual(actual, evidence)
        let wrong = LocalSentinelEvidenceReader(documents: root, identifier: identifier,
            version: LocalFixtureTrial.updateVersion, build: LocalFixtureTrial.updateBuild)
        do { _ = try await wrong.read(); XCTFail("Old report accepted as new") }
        catch { }
        let renamed = root.appendingPathComponent("other.json")
        try FileManager.default.moveItem(at: file, to: renamed)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: renamed)
        do { _ = try await reader.read(); XCTFail("Linked report accepted") }
        catch { }
    }
}
