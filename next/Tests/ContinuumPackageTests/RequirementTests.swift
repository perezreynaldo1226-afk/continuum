import Foundation
import XCTest
@testable import ContinuumPackage

final class RequirementTests: XCTestCase {
    /// Apple's signature on /bin/ls holds exactly our requirement set for `identifier "com.apple.ls" and anchor apple`.
    func testApplesOwnRequirementRebuilds() throws {
        let slices = try CodeSignature.slices(try Data(contentsOf: URL(fileURLWithPath: "/bin/ls")))
        for (architecture, slice) in slices {
            let signature = try CodeSignature(slice: slice)
            XCTAssertEqual(signature.blobs[2], Requirement.set(designated: Requirement.apple(identifier: "com.apple.ls")), architecture)
        }
    }

    /// Apple's requirement compiler (csreq, which compiles text and signs nothing) gives the same bytes.
    func testDeveloperRequirementMatchesApplesCompiler() throws {
        let tool = URL(fileURLWithPath: "/usr/bin/csreq")
        guard FileManager.default.isExecutableFile(atPath: tool.path) else { throw XCTSkip("no csreq") }
        for (identifier, name) in [("org.example.sentinel.ABCDE12345", "Apple Development: Example Person (ABCDE12345)"),
                                   ("a.b", "x"), ("org.example.app", "Apple Development: A (Z)")] {
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("req-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: out) }
            let process = Process()
            process.executableURL = tool
            process.arguments = ["-r", "=identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.CN] = \"\(name)\" and certificate 1[field.1.2.840.113635.100.6.2.1] exists",
                                 "-b", out.path]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertEqual(try Data(contentsOf: out), Requirement.developer(identifier: identifier, certificateName: name), identifier)
        }
    }
}
