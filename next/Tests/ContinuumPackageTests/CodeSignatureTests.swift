import XCTest
@testable import ContinuumPackage

final class SignatureHashTests: XCTestCase {
    /// Apple's own signature on a system program, read and re-hashed by Continuum's code.
    func testApplesSignatureOnASystemProgramChecksOut() throws {
        let program = try Data(contentsOf: URL(fileURLWithPath: "/bin/ls"))
        let slices = try CodeSignature.slices(program)
        XCTAssertFalse(slices.isEmpty)
        for (architecture, slice) in slices {
            let signature = try CodeSignature(slice: slice)
            XCTAssertTrue(signature.directories.contains { $0.hashType == .sha256 }, architecture)
            XCTAssertEqual(signature.directories.first?.identifier, "com.apple.ls", architecture)
            XCTAssertNotNil(signature.blobs[0x10000], "\(architecture): Apple's CMS signature is present")
            let findings = signature.check(slice: slice, infoPlist: nil, codeResources: nil)
            XCTAssertTrue(findings.ok, "\(architecture): \(findings.problems)")

            // One changed byte in the code is found.
            var changed = slice
            changed[changed.startIndex + 0x4100] ^= 0x01
            XCTAssertEqual(signature.check(slice: changed, infoPlist: nil, codeResources: nil).code.count, signature.directories.count, architecture)
        }
    }

    func testAnUnsignedProgramIsReportedAsUnsigned() {
        var header = Data()
        for value: UInt32 in [0xFEED_FACF, 0x0100_000C, 0, 2, 0, 0, 0, 0] { withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) } }
        XCTAssertThrowsError(try CodeSignature(slice: header))
    }
}
