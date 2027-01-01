import XCTest
@testable import ContinuumMacCore

final class SigningEquivalenceTests: XCTestCase {
    private func le32(_ n: UInt32) -> Data { Data(withUnsafeBytes(of: n.littleEndian, Array.init)) }
    private func le64(_ n: UInt64) -> Data { Data(withUnsafeBytes(of: n.littleEndian, Array.init)) }

    private func segment(_ name: String, at: UInt64, size: UInt64, vm: UInt64) -> Data {
        let label = Data(name.utf8)
        var result = le32(0x19) + le32(72) + label + Data(repeating: 0, count: 16 - label.count)
        for field in [0x100000000 + at, vm, at, size] { result.append(le64(field)) }
        for field in [UInt32(1), 1, 0, 0] { result.append(le32(field)) }
        return result
    }

    private func program(signatureSize: Int, signatureByte: UInt8 = 0xAA) -> Data {
        let text = segment("__TEXT", at: 0, size: 256, vm: 4096)
        let link = segment("__LINKEDIT", at: 256, size: UInt64(32 + signatureSize), vm: 4096)
        let command = le32(0x1D) + le32(16) + le32(288) + le32(UInt32(signatureSize))
        var header = Data()
        let commandSize = UInt32(text.count + link.count + command.count)
        let fields: [UInt32] = [0xFEED_FACF, 0x0100_000C, 0, 2, 3, commandSize, 0, 0]
        for field in fields { header.append(le32(field)) }
        let prefix = header + text + link + command
        return prefix + Data(repeating: 0x42, count: 288 - prefix.count) + Data(repeating: signatureByte, count: signatureSize)
    }

    func testOnlyTerminalSignatureMayChange() throws {
        let original = program(signatureSize: 32), candidate = program(signatureSize: 64, signatureByte: 0xBB)
        let report = try SigningEquivalence.compare(original: original, candidate: candidate)
        XCTAssertEqual(report.comparedPrefixBytes, 288)
        XCTAssertNotEqual(report.originalSHA256, report.candidateSHA256)
        XCTAssertFalse(report.installEligible)
    }

    func testExecutableAndLinkeditDataCannotChange() {
        let original = program(signatureSize: 32)
        for index in [210, 260, 24, 104 + 56] {
            var candidate = program(signatureSize: 64)
            candidate[index] ^= 1
            XCTAssertThrowsError(try SigningEquivalence.compare(original: original, candidate: candidate)) {
                XCTAssertEqual($0 as? SigningEquivalenceProblem, .executableChanged)
            }
        }
    }

    func testFatAndDifferentArchitectureRefused() {
        let original = program(signatureSize: 32)
        var wrong = original
        wrong.replaceSubrange(4..<8, with: le32(0x01000007))
        XCTAssertThrowsError(try SigningEquivalence.compare(original: original, candidate: wrong)) {
            XCTAssertEqual($0 as? SigningEquivalenceProblem, .unsupportedProgram)
        }
    }

    func testSignatureSlotAndTrailingBytesRefused() {
        let original = program(signatureSize: 32)
        var removed = original
        removed.replaceSubrange(176..<180, with: le32(0x24))
        XCTAssertThrowsError(try SigningEquivalence.compare(original: original, candidate: removed)) {
            XCTAssertEqual($0 as? SigningEquivalenceProblem, .missingSignatureSlot)
        }
        var trailing = program(signatureSize: 64)
        trailing.append(0)
        XCTAssertThrowsError(try SigningEquivalence.compare(original: original, candidate: trailing))
        var invalid = program(signatureSize: 64)
        invalid.replaceSubrange(184..<188, with: le32(200))
        XCTAssertThrowsError(try SigningEquivalence.compare(original: original, candidate: invalid))
    }

    func testLinkeditVirtualSizeAndOverlappingSegmentsRefused() {
        let original = program(signatureSize: 32)
        var wrong = program(signatureSize: 64)
        wrong.replaceSubrange((104 + 32)..<(104 + 40), with: le64(1))
        XCTAssertThrowsError(try SigningEquivalence.compare(original: original, candidate: wrong)) {
            XCTAssertEqual($0 as? SigningEquivalenceProblem, .unsupportedLinkEdit)
        }
        var overlap = program(signatureSize: 64)
        overlap.replaceSubrange((32 + 48)..<(32 + 56), with: le64(270))
        XCTAssertThrowsError(try SigningEquivalence.compare(original: original, candidate: overlap)) {
            XCTAssertEqual($0 as? SigningEquivalenceProblem, .unsupportedLinkEdit)
        }
    }
}
