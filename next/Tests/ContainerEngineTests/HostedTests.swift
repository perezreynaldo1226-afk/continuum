#if os(macOS)
import ContinuumCore
import CryptoKit
import XCTest
@testable import ContainerEngine

/// Hosted app folders: prepared from a package, each with its own empty data, refused when the program can't be
/// loaded, and started by a one-time request. Programs are built with the iPhone SDK; nothing is signed here.
final class HostedTests: XCTestCase {
    var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("continuum-hosted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    /// A package with one app whose program is a library (`library`) or an ordinary program.
    /// `executable`: a different CFBundleExecutable, made a folder inside the app (to check it's refused).
    func package(_ name: String, identifier: String, library: Bool, executable: String? = nil) throws -> URL {
        let work = folder.appendingPathComponent("build-\(name)")
        let app = work.appendingPathComponent("Payload/\(name).app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let source = work.appendingPathComponent("main.c")
        try Data("int main(int argc, char **argv) { return 0; }\n".utf8).write(to: source)
        let clang = Process()
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        clang.arguments = ["--sdk", "iphoneos", "clang", "-arch", "arm64", "-mios-version-min=16.0"] + (library ? ["-dynamiclib"] : [])
            + [source.path, "-o", app.appendingPathComponent(name).path]
        try clang.run(); clang.waitUntilExit()
        XCTAssertEqual(clang.terminationStatus, 0)
        try FileManager.default.removeItem(at: source)
        if let executable { try FileManager.default.createDirectory(at: app.appendingPathComponent(executable), withIntermediateDirectories: false) }
        let info: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleExecutable": executable ?? name, "CFBundleName": name,
                                   "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1", "CFBundlePackageType": "APPL",
                                   "MinimumOSVersion": "16.0", "CFBundleSupportedPlatforms": ["iPhoneOS"]]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Info.plist"))
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = work
        zip.arguments = ["-q", "-r", "-X", "\(name).ipa", "Payload"]
        try zip.run(); zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)
        return work.appendingPathComponent("\(name).ipa")
    }

    func testEachHostedAppHasItsOwnDataAndLaunchesOnce() throws {
        let store = HostedStore(root: folder.appendingPathComponent("root"))
        let firstPackage = try package("First", identifier: "org.example.first", library: true)
        let secondPackage = try package("Second", identifier: "org.example.second", library: true)
        let first = try store.prepare(firstPackage, report: ContainerEngine().inspect(firstPackage), id: UUID())
        let second = try store.prepare(secondPackage, report: ContainerEngine().inspect(secondPackage), id: UUID())
        XCTAssertEqual(store.apps().map(\.name), ["First", "Second"])
        XCTAssertEqual(first.bundleIdentifier, "org.example.first")
        XCTAssertEqual(first.dataLocation, .hosted(folder: "Hosted/\(first.id.uuidString)/Data"))

        // Each has its own data folder, with the usual folders, apart from the other's and from its app.
        XCTAssertNotEqual(store.data(first), store.data(second))
        for path in ["Documents", "Library/Preferences", "Library/Caches", "tmp"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.data(first).appendingPathComponent(path).path), path)
        }
        XCTAssertFalse(store.bundle(first).path.hasPrefix(store.data(first).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.bundle(first).appendingPathComponent("First").path))

        // A launch request is used once.
        XCTAssertNil(store.takeLaunch())
        XCTAssertNil(store.lastOpened(second))
        try store.requestLaunch(second)
        let opened = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(store.takeLaunch(now: opened), second)
        XCTAssertNil(store.takeLaunch())
        XCTAssertEqual(store.lastOpened(second), opened)
        XCTAssertNil(store.lastOpened(first))

        // Preparing the same id twice is refused; removing keeps the data only when asked.
        XCTAssertThrowsError(try store.prepare(firstPackage, report: ContainerEngine().inspect(firstPackage), id: first.id))
        try Data("kept".utf8).write(to: store.data(first).appendingPathComponent("Documents/note"))
        try store.remove(first, keepingData: true)
        XCTAssertEqual(store.apps().map(\.name), ["Second"])
        XCTAssertEqual(try Data(contentsOf: store.data(first).appendingPathComponent("Documents/note")), Data("kept".utf8))
        try store.requestLaunch(second)
        try store.remove(second)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.data(second).path))
        XCTAssertNil(store.takeLaunch(), "removing an app withdraws its launch request")
        XCTAssertThrowsError(try store.requestLaunch(second))
    }

    func testProgramNamesAreOnePlainFile() {
        for bad in ["", ".", "..", "a/b", "/abs", "a\u{0}b", String(repeating: "x", count: 256)] {
            XCTAssertFalse(HostedStore.isProgramName(bad), bad.debugDescription)
        }
        for good in ["Sentinel", "My App", "a.b", String(repeating: "x", count: 255)] { XCTAssertTrue(HostedStore.isProgramName(good), good) }
    }

    func testAProgramThatIsAFolderIsRefusedAndLeavesNothing() throws {
        let store = HostedStore(root: folder.appendingPathComponent("root"))
        let odd = try package("Odd", identifier: "org.example.odd", library: true, executable: "Inner")
        let id = UUID()
        // The package reader already refuses it; if it ever didn't, prepare's own check would.
        XCTAssertThrowsError(try store.prepare(odd, report: ContainerEngine().inspect(odd), id: id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder(id).path))
        let inner = folder.appendingPathComponent("a-folder")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: false)
        XCTAssertThrowsError(try HostedStore.requireRegularFile(inner)) { error in
            XCTAssertEqual((error as? EngineError)?.message, "Its program isn't a plain file.")
        }
        let link = folder.appendingPathComponent("a-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder.appendingPathComponent("build-Odd/Payload/Odd.app/Info.plist"))
        XCTAssertThrowsError(try HostedStore.requireRegularFile(link), "a link isn't the program itself")
        XCTAssertThrowsError(try HostedStore.programDigest(link))
    }

    func testAPreparedAppRecordsItsProgramAndOnlyItsHeaderIsRead() throws {
        let store = HostedStore(root: folder.appendingPathComponent("root"))
        let library = try package("Lib", identifier: "org.example.lib", library: true)
        let app = try store.prepare(library, report: ContainerEngine().inspect(library), id: UUID())
        let program = store.bundle(app).appendingPathComponent(app.executable)
        let bytes = try Data(contentsOf: program)
        XCTAssertEqual(app.programSHA256, SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(store.apps().first?.programSHA256, app.programSHA256, "kept in app.json")
        let header = try HostedStore.programHeader(program)
        let commands = bytes.subdata(in: 20..<24).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
        XCTAssertEqual(header, bytes.prefix(32 + commands))
        XCTAssertLessThan(header.count, bytes.count)
        // A changed program no longer matches what was recorded (the runtime refuses it before loading).
        var changed = bytes
        changed[changed.count - 1] ^= 0xFF
        try changed.write(to: program)
        XCTAssertNotEqual(try HostedStore.programDigest(program), app.programSHA256)
        // A header that claims more load commands than the file has is refused.
        var short = bytes.prefix(64)
        short.replaceSubrange(20..<24, with: [0xFF, 0xFF, 0x00, 0x00])
        try Data(short).write(to: program)
        XCTAssertThrowsError(try HostedStore.programHeader(program))
    }

    func testAnOrdinaryAppProgramIsRefusedAndLeavesNothing() throws {
        let store = HostedStore(root: folder.appendingPathComponent("root"))
        let ordinary = try package("Plain", identifier: "org.example.plain", library: false)
        let id = UUID()
        XCTAssertThrowsError(try store.prepare(ordinary, report: ContainerEngine().inspect(ordinary), id: id)) { error in
            XCTAssertTrue((error as? EngineError)?.message.contains("ordinary app program") == true, "\(error)")
        }
        XCTAssertEqual(store.apps(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder(id).path))
    }
}
#endif
