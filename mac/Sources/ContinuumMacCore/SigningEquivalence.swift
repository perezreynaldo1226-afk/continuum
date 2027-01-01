import Foundation

public enum SigningEquivalenceProblem: Error, Equatable, Sendable {
    case unsupportedProgram
    case malformedCommands
    case missingSignatureSlot
    case unsupportedLinkEdit
    case executableChanged
}

// Conservative byte-equivalence check for a thin arm64 program with an
// existing LC_CODE_SIGNATURE slot. A re-sign may change ONLY the terminal
// signature bytes and three size fields required to accommodate them.
// This is not a signature or entitlement validation; combine with the
// independent system verifier. Unsupported layouts fail closed, never
// fall back to comparing just the executable's name or code hash claims.
public struct SigningEquivalenceReport: Equatable, Sendable {
    public let originalSHA256: String
    public let candidateSHA256: String
    public let comparedPrefixBytes: Int
    public let installEligible = false
}

public enum SigningEquivalence {
    private struct Layout {
        let signatureOffset: Int
        let signatureCommand: Int
        let linkeditCommand: Int
    }

    public static func compare(original: Data, candidate: Data) throws -> SigningEquivalenceReport {
        let a = Data(original), b = Data(candidate)
        let first = try layout(a), second = try layout(b)
        guard first.signatureOffset == second.signatureOffset,
              first.signatureCommand == second.signatureCommand,
              first.linkeditCommand == second.linkeditCommand
        else { throw SigningEquivalenceProblem.executableChanged }
        var left = a.subdata(in: 0..<first.signatureOffset)
        var right = b.subdata(in: 0..<second.signatureOffset)
        // LC_CODE_SIGNATURE.datasize; __LINKEDIT.vmsize and filesize.
        // Offsets, segment protections, every other load command, and all
        // bytes preceding the signature remain exact.
        for range in [(first.signatureCommand + 12)..<(first.signatureCommand + 16),
                      (first.linkeditCommand + 32)..<(first.linkeditCommand + 40),
                      (first.linkeditCommand + 48)..<(first.linkeditCommand + 56)] {
            left.replaceSubrange(range, with: Data(repeating: 0, count: range.count))
            right.replaceSubrange(range, with: Data(repeating: 0, count: range.count))
        }
        guard left == right else { throw SigningEquivalenceProblem.executableChanged }
        return SigningEquivalenceReport(originalSHA256: SigningIdentityMatcher.digest(a),
                                        candidateSHA256: SigningIdentityMatcher.digest(b),
                                        comparedPrefixBytes: first.signatureOffset)
    }

    private static func layout(_ bytes: Data) throws -> Layout {
        guard bytes.count >= 32, bytes.count <= SigningRehearsal.largest,
              bytes.u32(0) == 0xFEED_FACF, bytes.u32(4) == 0x0100_000C
        else { throw SigningEquivalenceProblem.unsupportedProgram }
        let count = Int(bytes.u32(16)), size = Int(bytes.u32(20))
        guard count <= 4096, size <= bytes.count - 32, count <= size / 8 else {
            throw SigningEquivalenceProblem.malformedCommands
        }
        let commandsEnd = 32 + size
        var offset = 32
        var signature: (at: Int, start: Int, size: Int)?
        var linkedit: (at: Int, start: Int, size: Int)?
        var otherSegments: [Range<Int>] = []
        for _ in 0..<count {
            guard offset <= commandsEnd - 8 else { throw SigningEquivalenceProblem.malformedCommands }
            let cmd = bytes.u32(offset), length = Int(bytes.u32(offset + 4))
            guard length >= 8, length % 8 == 0, length <= commandsEnd - offset else {
                throw SigningEquivalenceProblem.malformedCommands
            }
            if cmd == 0x1D {
                guard length == 16, signature == nil else { throw SigningEquivalenceProblem.malformedCommands }
                let start = Int(bytes.u32(offset + 8)), len = Int(bytes.u32(offset + 12))
                guard start >= commandsEnd, start <= bytes.count, len > 0, len == bytes.count - start else {
                    throw SigningEquivalenceProblem.missingSignatureSlot
                }
                signature = (offset, start, len)
            } else if cmd == 0x19 { // LC_SEGMENT_64
                guard length >= 72 else { throw SigningEquivalenceProblem.malformedCommands }
                let sections = Int(bytes.u32(offset + 64))
                guard sections <= (length - 72) / 80, length == 72 + sections * 80,
                      let start = Int(exactly: little64(bytes, offset + 40)),
                      let fileSize = Int(exactly: little64(bytes, offset + 48)),
                      start <= bytes.count, fileSize <= bytes.count - start
                else { throw SigningEquivalenceProblem.malformedCommands }
                let segmentName = bytes.subdata(in: (offset + 8)..<(offset + 24))
                let expected = Data("__LINKEDIT".utf8) + Data(repeating: 0, count: 6)
                if segmentName == expected {
                    let vm = little64(bytes, offset + 32)
                    // A terminal linkedit segment with no sections. Reject
                    // unusually padded and inconsistent virtual sizes.
                    guard linkedit == nil, sections == 0, fileSize > 0,
                          start >= commandsEnd, fileSize == bytes.count - start,
                          vm >= UInt64(fileSize), vm - UInt64(fileSize) < 16 * 1024,
                          vm == UInt64(fileSize) || vm % 4096 == 0
                    else { throw SigningEquivalenceProblem.unsupportedLinkEdit }
                    linkedit = (offset, start, fileSize)
                } else if fileSize > 0 {
                    otherSegments.append(start..<(start + fileSize))
                }
            }
            offset += length
        }
        guard offset == commandsEnd else { throw SigningEquivalenceProblem.malformedCommands }
        guard let signature else { throw SigningEquivalenceProblem.missingSignatureSlot }
        guard let linkedit, signature.start >= linkedit.start,
              otherSegments.allSatisfy({ $0.upperBound <= linkedit.start })
        else { throw SigningEquivalenceProblem.unsupportedLinkEdit }
        return Layout(signatureOffset: signature.start, signatureCommand: signature.at, linkeditCommand: linkedit.at)
    }

    private static func little64(_ bytes: Data, _ at: Int) -> UInt64 {
        UInt64(bytes.u32(at)) | UInt64(bytes.u32(at + 4)) << 32
    }
}
