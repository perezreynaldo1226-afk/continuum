#if os(macOS)
import AccountEngine
import ContinuumCore
import Foundation
@testable import MacSigningAdapter
import XCTest

final class MacBootstrapRecoveryTests: XCTestCase {
    private let team = "ABCDEFGHIJ"
    private let identifier = "org.continuum.next.ABCDEFGHIJ"

    func testSeparateReservationsAndLegacyFailureClosed() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        func phase() throws -> MacBootstrapRecovery.Phase {
            try MacBootstrapRecovery.phase(identifier: identifier, team: team, directory: directory)
        }
        XCTAssertEqual(try phase(), .newRequest)
        XCTAssertThrowsError(try MacBootstrapRecovery.reserveProfile(identifier: identifier, team: team, directory: directory))
        try MacBootstrapRecovery.reserveRegistration(identifier: identifier, team: team, directory: directory)
        XCTAssertEqual(try phase(), .registrationReserved)
        XCTAssertThrowsError(try MacBootstrapRecovery.reserveRegistration(identifier: identifier, team: team, directory: directory))
        try MacBootstrapRecovery.reserveProfile(identifier: identifier, team: team, directory: directory)
        XCTAssertEqual(try phase(), .profileRequestReserved)
        XCTAssertThrowsError(try MacBootstrapRecovery.reserveProfile(identifier: identifier, team: team, directory: directory))
        let attempt = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "attempt" })
        try Data().write(to: attempt)
        XCTAssertEqual(try phase(), .legacyOrUncertain)
    }

    func testPrivateProfileCacheNeverOverwritesOrFollowsLinks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = String(repeating: "a", count: 64), other = String(repeating: "b", count: 64)
        let inert = Data([1, 2, 3])
        XCTAssertNil(try MacBootstrapRecovery.loadBytes(key: key, directory: directory))
        try MacBootstrapRecovery.saveBytes(inert, key: key, directory: directory)
        try MacBootstrapRecovery.saveBytes(inert, key: key, directory: directory)
        XCTAssertEqual(try MacBootstrapRecovery.loadBytes(key: key, directory: directory), inert)
        XCTAssertThrowsError(try MacBootstrapRecovery.saveBytes(Data([4]), key: key, directory: directory))
        XCTAssertThrowsError(try MacBootstrapRecovery.saveBytes(Data(), key: other, directory: directory))
        XCTAssertThrowsError(try MacBootstrapRecovery.saveBytes(Data(count: 4 * 1024 * 1024 + 1), key: other, directory: directory))
        let original = directory.appendingPathComponent(key + ".profile")
        let link = directory.appendingPathComponent(other + ".profile")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        XCTAssertThrowsError(try MacBootstrapRecovery.loadBytes(key: other, directory: directory))
        XCTAssertThrowsError(try MacBootstrapRecovery.saveBytes(inert, key: other, directory: directory))
        XCTAssertEqual(try MacBootstrapRecovery.loadBytes(key: key, directory: directory), inert)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: original.path)
        XCTAssertThrowsError(try MacBootstrapRecovery.loadBytes(key: key, directory: directory))
    }

    func testRegistrationOnlyReconcilesExactNewerPositiveEvidence() {
        let now = Date(timeIntervalSince1970: 1000)
        func snapshot(_ ids: [String], at: Date? = nil, complete: Bool = true) -> PortalSnapshot {
            PortalSnapshot(team: team, takenAt: at ?? now, isComplete: complete, identifiers: ids, remaining: 0)
        }
        let request = AppIDRequest(team: team, identifier: identifier, askedAt: now.addingTimeInterval(-10))
        func check(_ s: PortalSnapshot, _ pending: [AppIDRequest]) -> Bool {
            MacBootstrapProvisioning.canReconcile(identifier: identifier, team: team, snapshot: s, pending: pending, now: now)
        }
        XCTAssertTrue(check(snapshot([identifier]), [request]))
        XCTAssertFalse(check(snapshot([]), [request]))
        XCTAssertFalse(check(snapshot([identifier.lowercased()]), [request]))
        XCTAssertFalse(check(snapshot([identifier], at: request.askedAt), [request]))
        XCTAssertFalse(check(snapshot([identifier], complete: false), [request]))
        XCTAssertFalse(check(snapshot([identifier]), [request, AppIDRequest(team: team, identifier: "other", askedAt: request.askedAt)]))
        XCTAssertFalse(check(snapshot([identifier]), []))
    }
}
#endif
