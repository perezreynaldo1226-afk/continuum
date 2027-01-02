import XCTest
@testable import ContainerEngine

final class HostedWebDataTests: XCTestCase {
    var root: URL!
    var web: HostedWebData!
    let manager = FileManager.default

    override func setUpWithError() throws {
        root = manager.temporaryDirectory.appendingPathComponent("hosted-web-\(UUID().uuidString)")
        web = HostedWebData(library: root.appendingPathComponent("Library"), stash: root.appendingPathComponent("WebData"))
        try manager.createDirectory(at: web.library, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? manager.removeItem(at: root) }

    func write(_ text: String, _ part: String) throws {
        let file = web.library.appendingPathComponent(part).appendingPathComponent("jar")
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    func read(_ part: String) -> String? {
        (try? Data(contentsOf: web.library.appendingPathComponent(part).appendingPathComponent("jar"))).map { String(decoding: $0, as: UTF8.self) }
    }

    func testEachOwnerFindsOnlyItsOwnWebData() throws {
        try write("continuum", "Cookies")
        try web.use("A")
        XCTAssertNil(read("Cookies"), "A starts with none")
        try write("a", "Cookies"); try write("a-site", "WebKit")
        try web.use("B")
        XCTAssertNil(read("Cookies")); XCTAssertNil(read("WebKit"))
        try write("b", "Cookies")
        try web.use("A")
        XCTAssertEqual(read("Cookies"), "a"); XCTAssertEqual(read("WebKit"), "a-site")
        try web.use(HostedWebData.continuum)
        XCTAssertEqual(read("Cookies"), "continuum"); XCTAssertNil(read("WebKit"))
        try web.use("B")
        XCTAssertEqual(read("Cookies"), "b")
        XCTAssertEqual(web.owner, "B")
    }

    func testASwitchCutShortIsFinishedWithoutMixing() throws {
        try web.use("A"); try write("a", "Cookies"); try write("a-site", "WebKit")
        try web.use("B"); try write("b", "Cookies")
        try web.use("A")
        // Cut short after putting B's away and moving only A's cookies back.
        try web.use("B")
        let aSite = web.folder("A").appendingPathComponent("WebKit")
        try manager.createDirectory(at: aSite, withIntermediateDirectories: true)
        try manager.moveItem(at: web.library.appendingPathComponent("Cookies"), to: web.folder("B").appendingPathComponent("Cookies"))
        try web.save(.init(owner: "B", switching: .init(from: "B", to: "A", putAway: true)))
        try manager.moveItem(at: web.folder("A").appendingPathComponent("Cookies"), to: web.library.appendingPathComponent("Cookies"))
        try web.use("A")
        XCTAssertEqual(read("Cookies"), "a")
        try web.use("B")
        XCTAssertEqual(read("Cookies"), "b", "B's data stayed B's")
    }

    func testForgettingAnAppRemovesItsWebData() throws {
        try web.use("A"); try write("a", "Cookies")
        try web.forget("A")
        XCTAssertEqual(web.owner, HostedWebData.continuum)
        XCTAssertFalse(manager.fileExists(atPath: web.folder("A").path))
        try web.use("A")
        XCTAssertNil(read("Cookies"), "a new app of the same id starts clean")
    }
}
