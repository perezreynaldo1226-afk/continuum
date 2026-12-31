import Security
import XCTest
@testable import ContinuumMacCore

final class AccountTests: XCTestCase {
    // Throwaway RSA keys and self-signed certificates, made by /usr/bin/openssl in a temporary folder.
    func material(days: Int = 2) throws -> (cert: Data, key: SecKey) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("acct-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func run(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            p.arguments = args
            p.currentDirectoryURL = dir
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw XCTSkip("openssl failed: \(args.first ?? "")") }
        }
        try run(["genrsa", "-out", "k.pem", "2048"])
        try run(["rsa", "-in", "k.pem", "-outform", "DER", "-out", "k.der"])
        try run(["req", "-x509", "-new", "-key", "k.pem", "-subj", "/CN=Continuum Test", "-days", String(days), "-outform", "DER", "-out", "c.der"])
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPrivate]
        let key = try XCTUnwrap(SecKeyCreateWithData(try Data(contentsOf: dir.appendingPathComponent("k.der")) as CFData, attributes as CFDictionary, nil))
        return (try Data(contentsOf: dir.appendingPathComponent("c.der")), key)
    }

    func testTheKeyOfTheCertificate() throws {
        let (cert, key) = try material()
        let s = try XCTUnwrap(SigningKeyCheck.summary(certificateDER: cert, privateKey: key))
        XCTAssertEqual(s.key, .matches)
        XCTAssertEqual(s.commonName, "Continuum Test")
        XCTAssertEqual(s.fingerprint.count, 64)
        let after = try XCTUnwrap(s.notAfter)
        XCTAssertGreaterThan(after, Date().addingTimeInterval(24 * 3600))
        XCTAssertLessThan(after, Date().addingTimeInterval(3 * 24 * 3600))
    }

    func testAnotherKey() throws {
        let (cert, _) = try material()
        let (_, other) = try material()
        XCTAssertEqual(SigningKeyCheck.summary(certificateDER: cert, privateKey: other)?.key, .different)
        XCTAssertEqual(SigningKeyCheck.summary(certificateDER: cert, privateKey: nil)?.key, .noKeyHere)
        XCTAssertNil(SigningKeyCheck.summary(certificateDER: Data("not a certificate".utf8), privateKey: other))
    }

    let now = Date()
    func cert(_ key: KeyMatch, days: Double = 30, id: String = "a") -> CertificateSummary {
        CertificateSummary(fingerprint: String(repeating: id, count: 64), commonName: nil, notAfter: now.addingTimeInterval(days * 86400), key: key)
    }

    func snapshot(_ certs: [CertificateSummary], left: Int? = 5, registered: Bool? = true, complete: Bool = true) -> AccountSnapshot {
        AccountSnapshot(complete: complete, appIDsLeft: left, certificates: certs, deviceRegistered: registered, simulated: true)
    }

    func testReady() {
        let r = AccountPlanning.readiness(kind: .fresh, appIDs: 5, snapshot: snapshot([cert(.noKeyHere, id: "b"), cert(.matches, days: 10, id: "c"),
                                                                                       cert(.matches, days: 90, id: "d")]), now: now)
        XCTAssertEqual(r, .ready(certificate: String(repeating: "d", count: 64)))
    }

    func testNothingIsConcludedFromAPartialRead() {
        XCTAssertEqual(AccountPlanning.readiness(kind: .update, appIDs: 0, snapshot: snapshot([cert(.matches)], complete: false), now: now),
                       .unknown("The account's lists weren't read in full."))
    }

    func testCertificatesThatCantBeUsed() {
        for certs in [[cert(.noKeyHere)], [cert(.different)], [cert(.matches, days: 0.5)], [cert(.matches, days: -1)], []] {
            guard case let .needs(n) = AccountPlanning.readiness(kind: .update, appIDs: 0, snapshot: snapshot(certs), now: now) else { return XCTFail() }
            XCTAssertEqual(n, ["A certificate whose key is on this Mac, valid for more than a day."])
        }
        guard case let .needs(n) = AccountPlanning.readiness(kind: .update, appIDs: 0, snapshot: snapshot([cert(.unknown)]), now: now) else { return XCTFail() }
        XCTAssertEqual(n, ["Whether a certificate's key is on this Mac isn't known."])
    }

    func testAppIDsAndTheDeviceOnlyForAFreshInstall() {
        XCTAssertEqual(AccountPlanning.readiness(kind: .update, appIDs: 0, snapshot: snapshot([cert(.matches)], left: 0, registered: false), now: now),
                       .ready(certificate: String(repeating: "a", count: 64)))
        XCTAssertEqual(AccountPlanning.readiness(kind: .fresh, appIDs: 5, snapshot: snapshot([cert(.matches)], left: 4, registered: false), now: now),
                       .needs(["5 App IDs; 4 left. Free App IDs come back as they expire.", "This iPhone registered with the account, as its own decision."]))
        XCTAssertEqual(AccountPlanning.readiness(kind: .fresh, appIDs: 5, snapshot: snapshot([cert(.matches)], left: nil), now: now),
                       .unknown("How many App IDs are left isn't known."))
        XCTAssertEqual(AccountPlanning.readiness(kind: .fresh, appIDs: 5, snapshot: snapshot([cert(.matches)], registered: nil), now: now),
                       .unknown("Whether this iPhone is registered isn't known."))
    }

    func testNoAnswerSuggestsRevokingOrDeleting() {
        let cases = [snapshot([]), snapshot([cert(.different)], left: 0, registered: false), snapshot([cert(.unknown)], left: 0)]
        for s in cases {
            for kind in [InstallPlan.Kind.fresh, .update] {
                let text = "\(AccountPlanning.readiness(kind: kind, appIDs: 9, snapshot: s, now: now))".lowercased()
                for word in ["revoke", "delete", "remove", "reset", "new certificate"] { XCTAssertFalse(text.contains(word), word) }
            }
        }
    }

    func testTheSimulatedAccountSaysSo() throws {
        XCTAssertTrue(try SimulatedAccount.example.snapshot().simulated)
    }
}
