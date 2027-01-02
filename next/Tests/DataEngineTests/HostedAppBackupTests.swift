import DataEngine
import Foundation
import XCTest

final class HostedAppBackupTests: XCTestCase {
    var folder: URL!
    let password = "correct horse battery"

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("hosted-backup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    var available: Int { 50 * 1024 * 1024 * 1024 }

    func makeData(_ name: String, files: [String: String]) throws -> URL {
        let data = folder.appendingPathComponent(name).appendingPathComponent("Data")
        for (path, text) in files {
            let url = data.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        return data
    }

    func contents(_ data: URL) throws -> [String: String] {
        var found: [String: String] = [:]
        let base = data.resolvingSymlinksInPath().path
        for case let url as URL in FileManager.default.enumerator(at: data, includingPropertiesForKeys: [.isRegularFileKey])! {
            guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else { continue }
            found[String(url.resolvingSymlinksInPath().path.dropFirst(base.count + 1))] = try String(contentsOf: url, encoding: .utf8)
        }
        return found
    }

    func testABackupRestoresTheAppsDataExactlyAndLeavesNoPlainCopy() throws {
        let original = ["Documents/notes.txt": "hello", "Library/Preferences/x.plist": "prefs", "Library/Caches/deep/a/b.bin": "bytes"]
        let data = try makeData("app", files: original)
        let work = folder.appendingPathComponent("work")
        let target = folder.appendingPathComponent("out").appendingPathComponent(HostedAppBackup.fileName(app: "Probe/One", at: Date()))
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertFalse(target.lastPathComponent.contains("/"))
        try HostedAppBackup.create(data: data, identifier: "org.example.probe", to: target, password: password, work: work, available: available)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), [], "the plain copy is removed")
        XCTAssertFalse(try Data(contentsOf: target).range(of: Data("hello".utf8)) != nil, "the file is encrypted")

        // The app changes its data, then it's restored.
        try Data("changed".utf8).write(to: data.appendingPathComponent("Documents/notes.txt"))
        try Data("new".utf8).write(to: data.appendingPathComponent("Documents/later.txt"))
        try HostedAppBackup.restore(target, identifier: "org.example.probe", password: password, into: data, work: work, available: available)
        XCTAssertEqual(try contents(data), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: data.deletingLastPathComponent().path), ["Data"], "nothing left aside")
    }

    func testWrongPasswordOtherAppAndWeakPasswordAreRefusedAndChangeNothing() throws {
        let data = try makeData("app", files: ["Documents/a.txt": "one"])
        let work = folder.appendingPathComponent("work")
        let target = folder.appendingPathComponent("b.\(HostedAppBackup.fileExtension)")
        XCTAssertThrowsError(try HostedAppBackup.create(data: data, identifier: "a", to: target, password: "short", work: work, available: available)) {
            XCTAssertEqual($0 as? HostedAppBackup.Problem, .weakPassword)
        }
        try HostedAppBackup.create(data: data, identifier: "org.example.a", to: target, password: password, work: work, available: available)
        try Data("two".utf8).write(to: data.appendingPathComponent("Documents/a.txt"))
        XCTAssertThrowsError(try HostedAppBackup.restore(target, identifier: "org.example.a", password: "not the password", into: data, work: work, available: available)) {
            XCTAssertEqual($0 as? HostedAppBackup.Problem, .wrongPassword)
        }
        XCTAssertThrowsError(try HostedAppBackup.restore(target, identifier: "org.example.b", password: password, into: data, work: work, available: available)) {
            XCTAssertEqual($0 as? HostedAppBackup.Problem, .otherApp)
        }
        XCTAssertEqual(try contents(data), ["Documents/a.txt": "two"], "a refused restore changes nothing")
        let notABackup = folder.appendingPathComponent("x.\(HostedAppBackup.fileExtension)")
        try Data(repeating: 7, count: 100).write(to: notABackup)
        XCTAssertThrowsError(try HostedAppBackup.restore(notABackup, identifier: "org.example.a", password: password, into: data, work: work, available: available))
        XCTAssertEqual(try contents(data), ["Documents/a.txt": "two"])
    }

    func testSettingsTravelWithTheBackup() throws {
        let data = try makeData("app", files: ["Documents/a.txt": "a"])
        let settings = try makeData("settings", files: ["app.plist": "own", "group.x.plist": "group"]).deletingLastPathComponent().appendingPathComponent("Data")
        let work = folder.appendingPathComponent("work")
        let target = folder.appendingPathComponent("t.\(HostedAppBackup.fileExtension)")
        try HostedAppBackup.create(data: data, settings: settings, identifier: "org.example.a", to: target, password: password, work: work, available: available)
        var seen: [String: String] = [:]
        try HostedAppBackup.restore(target, identifier: "org.example.a", password: password, into: data, work: work, available: available) { saved in
            seen = try self.contents(saved)
        }
        XCTAssertEqual(seen, ["app.plist": "own", "group.x.plist": "group"])
        XCTAssertEqual(try contents(data), ["Documents/a.txt": "a"])
    }

    func testSecretsAreLeftOut() throws {
        let data = try makeData("app", files: ["Documents/keep.txt": "k", "Documents/device.mobileprovision": "secret"])
        let work = folder.appendingPathComponent("work")
        let target = folder.appendingPathComponent("s.\(HostedAppBackup.fileExtension)")
        try HostedAppBackup.create(data: data, identifier: "org.example.a", to: target, password: password, work: work, available: available)
        try HostedAppBackup.restore(target, identifier: "org.example.a", password: password, into: data, work: work, available: available)
        XCTAssertEqual(try contents(data), ["Documents/keep.txt": "k"])
    }

    func testProblemsReadAsTheirWords() {
        for problem: HostedAppBackup.Problem in [.weakPassword, .wrongPassword, .notEnoughSpace, .notABackup, .damaged, .otherApp, .exists, .inUse, .unreadable] {
            XCTAssertEqual((problem as Error).localizedDescription, problem.words)
        }
    }
}
