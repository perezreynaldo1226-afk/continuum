import Foundation
import XCTest

/// Runs the Data engine's original contract tests (the DataContractTests program) and requires them all to pass.
final class DataContractRunTests: XCTestCase {
    static func unlockAndRemove(_ folder: URL) {
        let manager = FileManager.default
        chmod(folder.path, 0o700)
        if let items = manager.enumerator(atPath: folder.path) {
            for case let item as String in items {
                let path = folder.appendingPathComponent(item).path
                var info = stat()
                guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) != S_IFLNK else { continue }
                chmod(path, (info.st_mode & S_IFMT) == S_IFDIR ? 0o700 : 0o600)
            }
        }
        try? manager.removeItem(at: folder)
    }

    func testTheOriginalBackupAndExportContractsPass() throws {
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let program = products.appendingPathComponent("DataContractTests")
        guard FileManager.default.isExecutableFile(atPath: program.path) else { return XCTFail("DataContractTests wasn't built at \(program.path)") }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("data-contract-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        // The contracts lock some folders on purpose; unlock them so the work folder can go (it's ~0.6 GB).
        defer { Self.unlockAndRemove(work) }
        let process = Process(), pipe = Pipe()
        process.executableURL = program
        process.arguments = [work.path]
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        print(output)
        XCTAssertEqual(process.terminationStatus, 0, output)
        XCTAssertTrue(output.contains("ALL DATA CONTRACT TESTS PASSED"), output)
    }
}
