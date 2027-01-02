#if os(macOS)
import Foundation
@testable import MacSigningAdapter
import XCTest

final class BundledPhoneArtifactTests: XCTestCase {
    private let pin = BundledPhonePin(revision: String(repeating: "a", count: 40), sha256: String(repeating: "b", count: 64),
        size: 123, identifier: "org.continuum.next", version: "1.0", build: "1")

    private func manifest(changes: [String: Any] = [:]) throws -> Data {
        var fields: [String: Any] = ["commit": pin.revision, "sha256": pin.sha256, "identifier": pin.identifier,
                                    "version": pin.version, "build": pin.build, "signed": false, "xcode": "Xcode test"]
        for (key, value) in changes { fields[key] = value }
        return try JSONSerialization.data(withJSONObject: fields)
    }

    func testManifestCannotSubstituteForCompiledPin() throws {
        XCTAssertNoThrow(try BundledPhoneArtifact.validateManifest(manifest(), expected: pin))
        let mutations: [[String: Any]] = [
            ["commit": String(repeating: "c", count: 40)], ["sha256": String(repeating: "d", count: 64)],
            ["identifier": "different.app"], ["version": "2.0"], ["build": "2"], ["signed": true], ["xcode": ""]
        ]
        for changes in mutations {
            XCTAssertThrowsError(try BundledPhoneArtifact.validateManifest(manifest(changes: changes), expected: pin))
        }
    }

    func testMissingWrongSizeAndLinkedPayloadRefused() throws {
        let fm = FileManager.default
        let resources = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let payload = resources.appendingPathComponent("PhonePayload", isDirectory: true)
        try fm.createDirectory(at: payload, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: resources) }
        try manifest().write(to: payload.appendingPathComponent("build.json"))
        XCTAssertThrowsError(try BundledPhoneArtifact.verify(resources: resources, expected: pin))
        let ipa = payload.appendingPathComponent("Continuum-unsigned.ipa")
        try Data("not an IPA".utf8).write(to: ipa)
        XCTAssertThrowsError(try BundledPhoneArtifact.verify(resources: resources, expected: pin))
        try fm.removeItem(at: ipa)
        let other = resources.appendingPathComponent("elsewhere")
        try Data(repeating: 0, count: pin.size).write(to: other)
        try fm.createSymbolicLink(at: ipa, withDestinationURL: other)
        XCTAssertThrowsError(try BundledPhoneArtifact.verify(resources: resources, expected: pin))
        try fm.removeItem(at: ipa)
        // Even exact-size bytes with an otherwise valid manifest are not sufficient.
        try Data(repeating: 0, count: pin.size).write(to: ipa)
        XCTAssertThrowsError(try BundledPhoneArtifact.verify(resources: resources, expected: pin))
    }
}
#endif
