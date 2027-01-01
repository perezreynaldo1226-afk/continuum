import Foundation
import XCTest

/// Runs the Data engine's original contract tests (the DataContractTests program) and requires them all to pass.
final class DataContractRunTests: XCTestCase {
    func testTheOriginalBackupAndExportContractsPass() throws {
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let program = products.appendingPathComponent("DataContractTests")
        guard FileManager.default.isExecutableFile(atPath: program.path) else { return XCTFail("DataContractTests wasn't built at \(program.path)") }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("data-contract-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: work) }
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
