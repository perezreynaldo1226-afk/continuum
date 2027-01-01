import ContinuumCore
import XCTest
@testable import ContainerEngine
@testable import SigningEngine

final class CodeSignatureTests: XCTestCase {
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

    /// Every part of a real signed package, when given: CONTINUUM_TEST_IPA=path
    func testEveryPartOfARealPackageChecksOut() throws {
        guard let path = ProcessInfo.processInfo.environment["CONTINUUM_TEST_IPA"] else { throw XCTSkip("no real package given") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("continuum-next-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let package = URL(fileURLWithPath: path)
        let report = try ContainerEngine().inspect(package)
        let app = try ContainerEngine().unpack(package, report: report, into: folder)
        var checked = 0
        for part in report.parts {
            guard let executable = part.executable else { continue }
            let root = part.path.isEmpty ? app : app.appendingPathComponent(part.path)
            let program = try Data(contentsOf: root.appendingPathComponent(executable))
            let info = try? Data(contentsOf: root.appendingPathComponent("Info.plist"))
            let resources = try? Data(contentsOf: root.appendingPathComponent("_CodeSignature/CodeResources"))
            for (architecture, slice) in try CodeSignature.slices(program) {
                let signature = try CodeSignature(slice: slice)
                let findings = signature.check(slice: slice, infoPlist: info, codeResources: resources)
                print("SIG", part.path.isEmpty ? "(app)" : part.path, architecture, signature.directories.map { "\($0.hashType) v\(String($0.version, radix: 16)) pages=\($0.codeHashes.count) special=\($0.specialHashes.keys.sorted())" }, findings.code.isEmpty ? "code OK" : findings.code, findings.seals.isEmpty ? "sealed" : findings.seals)
                // The program's own signature must check out; bundle seals are reported (an unsigned candidate has none).
                XCTAssertTrue(findings.code.isEmpty, "\(part.path): \(findings.code)")
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 0)
    }
}
