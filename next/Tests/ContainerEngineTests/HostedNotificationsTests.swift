import XCTest
@testable import ContainerRuntime
@testable import ContainerEngine
import ContinuumCore

final class HostedNotificationsTests: XCTestCase {
    let mine = UUID(), other = UUID()
    func tag(_ id: UUID) -> [AnyHashable: Any] { [HostedNotifications.ownerKey: id.uuidString, "app": "value"] }

    func testATapGoesToTheAppThatScheduledIt() {
        XCTAssertEqual(HostedNotifications.route(tag(mine), running: mine), .runningApp)
        XCTAssertEqual(HostedNotifications.route(tag(other), running: mine), .offer(other))
        XCTAssertEqual(HostedNotifications.route(tag(other), running: nil), .offer(other))
        XCTAssertEqual(HostedNotifications.route(["app": "value"], running: mine), .continuum, "untagged is Continuum's own")
        XCTAssertEqual(HostedNotifications.route([HostedNotifications.ownerKey: "not an id"], running: mine), .continuum)
    }

    func testAnAppSeesOnlyItsOwn() {
        let items: [[AnyHashable: Any]] = [tag(mine), tag(other), [:], tag(mine)]
        XCTAssertEqual(HostedNotifications.own(items, of: mine) { $0 }.count, 2)
        XCTAssertEqual(HostedNotifications.own(items, of: other) { $0 }.count, 1)
        XCTAssertTrue(HostedNotifications.own(items, of: UUID()) { $0 }.isEmpty)
    }
}

final class HostedReceiveTests: XCTestCase {
    func testASharedFileLandsInTheAppsInboxWithoutReplacingAnother() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hosted-receive-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HostedStore(root: root)
        let app = HostedApp(id: UUID(), name: "A", bundleIdentifier: "org.example.a", appFolder: "A.app", executable: "A",
                            source: PackageDigest(size: 1, sha256: String(repeating: "0", count: 64)), preparedAt: Date(), programSHA256: nil)
        let file = root.appendingPathComponent("notes.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("one".utf8).write(to: file)
        let first = try store.receive(file, for: app)
        try Data("two".utf8).write(to: file)
        let second = try store.receive(file, for: app)
        XCTAssertEqual(first.lastPathComponent, "notes.txt")
        XCTAssertEqual(second.lastPathComponent, "notes 2.txt")
        XCTAssertEqual(first.deletingLastPathComponent(), store.data(app).appendingPathComponent("Documents/Inbox", isDirectory: true))
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "one")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "two")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "the original is left for the caller")
    }
}
