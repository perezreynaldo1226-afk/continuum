import Foundation
import XCTest
@testable import ContinuumPackage

final class SignatureWriterTests: XCTestCase {
    func testDEREncodingOfEachKind() throws {
        let plist = try PropertyListSerialization.data(fromPropertyList: ["b": true, "a": "x", "n": 5, "l": ["y"], "f": false] as [String: Any],
                                                       format: .xml, options: 0)
        let der = try SignatureWriter.derEntitlements(plist)
        // [APPLICATION 16] { INTEGER 1, [CONTEXT 16] { a, b, f, l, n } } with keys in byte order.
        let expected: [UInt8] = [0x70, 0x2F, 0x02, 0x01, 0x01, 0xB0, 0x2A,
                                 0x30, 0x06, 0x0C, 0x01, 0x61, 0x0C, 0x01, 0x78,
                                 0x30, 0x06, 0x0C, 0x01, 0x62, 0x01, 0x01, 0xFF,
                                 0x30, 0x06, 0x0C, 0x01, 0x66, 0x01, 0x01, 0x00,
                                 0x30, 0x08, 0x0C, 0x01, 0x6C, 0x30, 0x03, 0x0C, 0x01, 0x79,
                                 0x30, 0x06, 0x0C, 0x01, 0x6E, 0x02, 0x01, 0x05]
        XCTAssertEqual(Array(der), expected)
        XCTAssertEqual(Array(SignatureWriter.der(0x0C, Data(count: 200)).prefix(3)), [0x0C, 0x81, 200])
        XCTAssertThrowsError(try SignatureWriter.derEntitlements(Data("not a plist".utf8)))
    }

    func testACodeDirectoryReadsBackAndChecks() throws {
        let program = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        var input = SignatureWriter.DirectoryInput(identifier: "org.example.a", teamIdentifier: "ABCDE12345", codeLimit: program.count)
        input.specialHashes = [5: CodeSignature.hash(Data("ents".utf8), .sha256)]
        let blob = try SignatureWriter.codeDirectory(input, program: program)
        let directory = try CodeSignature.directory(blob)
        XCTAssertEqual(directory.identifier, "org.example.a")
        XCTAssertEqual(directory.teamIdentifier, "ABCDE12345")
        XCTAssertEqual(directory.codeHashes.count, 3)
        XCTAssertEqual(directory.codeHashes[2], CodeSignature.hash(program.subdata(in: 8192..<10_000), .sha256))
        XCTAssertEqual(directory.specialHashes[5], input.specialHashes[5])
        XCTAssertEqual(directory.specialHashes[1], Data(count: 32))
        input.identifier = ""
        XCTAssertThrowsError(try SignatureWriter.codeDirectory(input, program: program))
    }

    /// Apple's own signature on a system program: rebuilding each CodeDirectory from its fields gives the same bytes.
    func testRebuildsApplesCodeDirectoriesByteForByte() throws {
        let program = try Data(contentsOf: URL(fileURLWithPath: "/bin/ls"))
        var rebuilt = 0
        for (architecture, slice) in try CodeSignature.slices(program) {
            let signature = try CodeSignature(slice: slice)
            for directory in signature.directories where directory.version == 0x20400 {
                XCTAssertEqual(try Self.rebuild(directory, slice), directory.blob, "\(architecture) \(directory.hashType)")
                rebuilt += 1
            }
        }
        if rebuilt == 0 { throw XCTSkip("/bin/ls has no version 0x20400 CodeDirectory on this system") }
    }

    /// Every part of a real package: its DER entitlements are exactly our encoding of its XML entitlements, and its
    /// CodeDirectory rebuilds byte for byte.
    func testRealPackagePartsMatchByteForByte() throws {
        guard let path = ProcessInfo.processInfo.environment["CONTINUUM_TEST_IPA"] else { throw XCTSkip("no real package given") }
        let zip = try ZipArchive(source: try FileSource(URL(fileURLWithPath: path)))
        var checkedDER = 0, checkedDirectories = 0, otherFormat = 0
        for entry in zip.entries where !entry.isDirectory && entry.isExecutable {
            let data = try zip.read(entry)
            guard let slices = try? CodeSignature.slices(data) else { continue }
            for (_, slice) in slices {
                guard let signature = try? CodeSignature(slice: slice) else { continue }
                if let xml = signature.blobs[5], let der = signature.blobs[7] {
                    // Only Apple's format ([APPLICATION 16], keys sorted) is compared; another tool's blob is counted.
                    if der.count > 8, der[der.startIndex + 8] == 0x70 {
                        XCTAssertEqual(SignatureWriter.blob(SignatureWriter.derEntitlementsMagic, try SignatureWriter.derEntitlements(xml.dropFirst(8))),
                                       der, entry.name)
                        checkedDER += 1
                    } else {
                        otherFormat += 1
                    }
                }
                for directory in signature.directories where directory.version == 0x20400 {
                    XCTAssertEqual(try Self.rebuild(directory, slice), directory.blob, entry.name)
                    checkedDirectories += 1
                }
            }
        }
        print("REBUILT \(checkedDirectories) CodeDirectories, \(checkedDER) DER entitlement blobs; \(otherFormat) in another tool's format")
        XCTAssertGreaterThan(checkedDER, 0)
        XCTAssertGreaterThan(checkedDirectories, 0)
    }

    /// Rebuilds a directory from its recorded fields, with every code page hashed again from the program.
    static func rebuild(_ directory: CodeSignature.Directory, _ slice: Data) throws -> Data {
        var input = SignatureWriter.DirectoryInput(identifier: directory.identifier, teamIdentifier: directory.teamIdentifier,
                                                   codeLimit: directory.codeLimit)
        input.flags = directory.flags
        input.hashType = directory.hashType
        input.pageSize = directory.pageSize
        input.specialHashes = directory.specialHashes
        input.platform = directory.blob[directory.blob.startIndex + 38]
        input.execSegmentBase = directory.execSegmentBase ?? 0
        input.execSegmentLimit = directory.execSegmentLimit ?? 0
        input.execSegmentFlags = directory.execSegmentFlags ?? 0
        return try SignatureWriter.codeDirectory(input, program: slice)
    }
}

extension SignatureWriterTests {
    /// Each signed program in a real package: cut at its signature, prepared with the same reserve and given a SuperBlob
    /// rebuilt from its own blobs, is the original byte for byte. With a different reserve and a rebuilt CodeDirectory,
    /// the program still reads and every code hash checks.
    func testRealProgramsRebuildAroundTheirSignatures() throws {
        guard let path = ProcessInfo.processInfo.environment["CONTINUUM_TEST_IPA"] else { throw XCTSkip("no real package given") }
        let zip = try ZipArchive(source: try FileSource(URL(fileURLWithPath: path)))
        var rebuilt = 0, resigned = 0
        for entry in zip.entries where !entry.isDirectory && entry.isExecutable {
            guard let slices = try? CodeSignature.slices(try zip.read(entry)) else { continue }
            for (_, slice) in slices {
                guard let range = try CodeSignature.signatureRange(slice), let signature = try? CodeSignature(slice: slice) else { continue }
                let original = slice.subdata(in: range)
                let count = Int(original.be32(8))
                let order = (0..<count).map { original.be32(12 + $0 * 8) }
                let blob = SignatureWriter.superBlob(order.map { ($0, signature.blobs[$0]!) })
                let prepared = try SignatureWriter.prepare(slice, reserve: range.count)
                XCTAssertEqual(prepared, slice.prefix(range.lowerBound), "\(entry.name): prepared header")
                XCTAssertEqual(try SignatureWriter.finish(prepared, superBlob: blob, reserve: range.count), slice, entry.name)
                rebuilt += 1

                // A larger reserve: the header changes, so the code hashes change; rebuild the directory and check.
                let reserve = (range.count + 0x4000 + 15) & ~15
                let bigger = try SignatureWriter.prepare(slice, reserve: reserve)
                guard let directory = signature.directories.first(where: { $0.version == 0x20400 }) else { continue }
                var input = SignatureWriter.DirectoryInput(identifier: directory.identifier, teamIdentifier: directory.teamIdentifier,
                                                           codeLimit: bigger.count)
                input.flags = directory.flags
                input.specialHashes = directory.specialHashes
                input.execSegmentBase = directory.execSegmentBase ?? 0
                input.execSegmentLimit = directory.execSegmentLimit ?? 0
                input.execSegmentFlags = directory.execSegmentFlags ?? 0
                let blobs = order.filter { $0 != 0 && !(0x1000..<0x1005).contains($0) }.map { ($0, signature.blobs[$0]!) }
                let resignedProgram = try SignatureWriter.finish(bigger, superBlob: SignatureWriter.superBlob(
                    [(0, try SignatureWriter.codeDirectory(input, program: bigger))] + blobs), reserve: reserve)
                let check = try CodeSignature(slice: resignedProgram).check(slice: resignedProgram, infoPlist: nil, codeResources: nil)
                XCTAssertEqual(check.code, [], entry.name)
                // Its __LINKEDIT and LC_CODE_SIGNATURE agree with the new layout (prepare refuses any other).
                XCTAssertEqual(try SignatureWriter.prepare(resignedProgram, reserve: reserve), bigger, entry.name)
                resigned += 1
            }
        }
        print("REBUILT \(rebuilt) programs byte for byte; RELAID \(resigned) with a larger signature")
        XCTAssertGreaterThan(rebuilt, 0)
    }

    func testPreparingRefusesProgramsItCantSign() {
        XCTAssertThrowsError(try SignatureWriter.prepare(Data("not a program".utf8), reserve: 16))
        XCTAssertThrowsError(try SignatureWriter.finish(Data(), superBlob: Data(count: 32), reserve: 16))
    }
}
