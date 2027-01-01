import Darwin
import Foundation
import Security
import XCTest
@testable import ContinuumMacCore

final class KeyCorrespondenceTests: XCTestCase {
    // All keys generated in memory for this test. No SecItem queries,
    // keychain import or trust change. OpenSSL only creates the certificate
    // from the test key inside a mode-0700 private temporary directory.
    private func ephemeralRSA() throws -> SecKey {
        let fields: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
             kSecAttrKeySizeInBits as String: 2048,
             kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false]]
        return try XCTUnwrap(SecKeyCreateRandomKey(fields as CFDictionary, nil))
    }

    private func certificate(for key: SecKey) throws -> Data {
        var template = Array(FileManager.default.temporaryDirectory.appendingPathComponent("continuum-proof.XXXXXX").path.utf8CString)
        let path = template.withUnsafeMutableBufferPointer { buffer -> String? in
            guard let base = buffer.baseAddress, mkdtemp(base) != nil else { return nil }
            return String(cString: base)
        }
        let folder = URL(fileURLWithPath: try XCTUnwrap(path), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let raw = try XCTUnwrap(SecKeyCopyExternalRepresentation(key, nil)) as Data
        let keyFile = folder.appendingPathComponent("ephemeral.der")
        try raw.write(to: keyFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFile.path)
        let certFile = folder.appendingPathComponent("fixture.der")
        let command = BoundedProcess(executable: URL(fileURLWithPath: "/usr/bin/openssl"),
            arguments: ["req", "-new", "-x509", "-key", keyFile.path, "-keyform", "DER",
                        "-days", "2", "-sha256", "-subj", "/CN=Continuum Temporary Proof Fixture",
                        "-outform", "DER", "-out", certFile.path], timeout: 15, limit: 64 * 1024)
        guard case let .exited(status, _, _, truncated) = command.run(), status == 0, !truncated else {
            throw KeyCorrespondenceProblem.malformedCertificate
        }
        try FileManager.default.removeItem(at: keyFile)
        return try Data(contentsOf: certFile)
    }

    private func plan(_ certificate: Data) -> InstallPlan {
        InstallPlan(kind: .fresh, device: "fixture", appIdentifier: "org.continuum.fixture.device-trial",
                    version: "1", build: "1", packageSHA256: String(repeating: "a", count: 64),
                    signedSHA256: nil, signerSHA256: SigningIdentityMatcher.digest(certificate),
                    profiles: ["host": String(repeating: "b", count: 64)], budget: ResourceBudget(), before: nil)
    }

    func testActualDisposableCertificateAndPrivateKeyMatch() throws {
        let key = try ephemeralRSA(), cert = try certificate(for: key), p = plan(cert)
        let first = try KeyCorrespondence.prove(privateKey: key, leafDER: cert, plan: p)
        XCTAssertEqual(first.planDigest, p.digest)
        XCTAssertEqual(first.certificateSHA256, p.signerSHA256)
        XCTAssertTrue(first.privateKeyMatched)
        XCTAssertFalse(first.appleTrustEstablished)
        XCTAssertFalse(first.installEligible)
        // Fresh random challenge, same evidence binding, no signature exposed.
        XCTAssertEqual(try KeyCorrespondence.prove(privateKey: key, leafDER: cert, plan: p), first)
    }

    func testWrongPrivateKeyAndWrongCertificateFail() throws {
        let key = try ephemeralRSA(), cert = try certificate(for: key), p = plan(cert)
        let different = try ephemeralRSA()
        XCTAssertThrowsError(try KeyCorrespondence.prove(privateKey: different, leafDER: cert, plan: p)) {
            XCTAssertEqual($0 as? KeyCorrespondenceProblem, .wrongPrivateKey)
        }
        var wrong = p
        wrong.signerSHA256 = String(repeating: "c", count: 64)
        XCTAssertThrowsError(try KeyCorrespondence.prove(privateKey: key, leafDER: cert, plan: wrong)) {
            XCTAssertEqual($0 as? KeyCorrespondenceProblem, .wrongCertificate)
        }
        let invalid = Data("not a certificate".utf8)
        XCTAssertThrowsError(try KeyCorrespondence.prove(privateKey: key, leafDER: invalid, plan: plan(invalid))) {
            XCTAssertEqual($0 as? KeyCorrespondenceProblem, .malformedCertificate)
        }
    }

    func testPublicOnlyKeyCannotProvePossession() throws {
        let key = try ephemeralRSA(), cert = try certificate(for: key)
        let publicOnly = try XCTUnwrap(SecKeyCopyPublicKey(key))
        XCTAssertThrowsError(try KeyCorrespondence.prove(privateKey: publicOnly, leafDER: cert, plan: plan(cert))) {
            XCTAssertEqual($0 as? KeyCorrespondenceProblem, .unsupportedKey)
        }
    }
}
