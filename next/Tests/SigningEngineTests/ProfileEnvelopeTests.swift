import ContinuumCore
@testable import SigningEngine
import Foundation
import Security
import XCTest

final class DERTests: XCTestCase {
    func testStrictFormsAreRequired() throws {
        XCTAssertEqual(try DER.parse(Data([0x04, 0x02, 0xAB, 0xCD])).content, Data([0xAB, 0xCD]))
        XCTAssertEqual(try DER.parse(Data([0x04, 0x81, 0x80] + [UInt8](repeating: 7, count: 0x80))).content.count, 0x80)
        for bad: [UInt8] in [
            [0x04, 0x03, 0xAB],                  // truncated
            [0x04, 0x01, 0xAB, 0xCD],            // trailing byte
            [0x24, 0x80, 0x04, 0x00, 0x00, 0x00],// indefinite length
            [0x04, 0x81, 0x01, 0xAB],            // long form for a short length
            [0x04, 0x82, 0x00, 0x81] + [UInt8](repeating: 0, count: 0x81), // leading zero in the length
            [0x1F, 0x81, 0x01, 0x00],            // multi-octet tag
        ] {
            XCTAssertThrowsError(try DER.parse(Data(bad)), "\(bad.prefix(4))")
        }
    }

    func testTimesAndIdentifiers() throws {
        let utc = try DER.parse(Data([0x17, 0x0D] + Array("270101225219Z".utf8))).time()
        XCTAssertEqual(utc, Date(timeIntervalSince1970: 1_798_843_939))
        let old = try DER.parse(Data([0x17, 0x0D] + Array("991231235959Z".utf8))).time()
        XCTAssertEqual(old, Date(timeIntervalSince1970: 946_684_799))
        let general = try DER.parse(Data([0x18, 0x0F] + Array("20500101000000Z".utf8))).time()
        XCTAssertEqual(general, Date(timeIntervalSince1970: 2_524_608_000))
        for bad in ["270101225219", "2701012252Z", "271301225219Z", "270230225219Z", "27010122521aZ"] {
            XCTAssertThrowsError(try DER.parse(Data([0x17, UInt8(bad.utf8.count)] + Array(bad.utf8))).time(), bad)
        }
        XCTAssertEqual(try DER.parse(Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02])).objectIdentifier(),
                       "1.2.840.113549.1.7.2")
        XCTAssertEqual(try DER.parse(Data([0x06, 0x05, 0x2B, 0x0E, 0x03, 0x02, 0x1A])).objectIdentifier(), "1.3.14.3.2.26")
        XCTAssertThrowsError(try DER.parse(Data([0x06, 0x02, 0x2A, 0x86])).objectIdentifier())
    }
}

/// A real provisioning profile, given with CONTINUUM_TEST_PROFILE (never committed: it names a team and a device).
final class ProfileEnvelopeTests: XCTestCase {
    private func realProfile() throws -> Data {
        guard let path = ProcessInfo.processInfo.environment["CONTINUUM_TEST_PROFILE"] else { throw XCTSkip("no real profile given") }
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }

    func testTheEnvelopeOpensAndReadsLikeTheMacDecoder() throws {
        let file = try realProfile()
        let content = try ProfileEnvelope.open(file)
        let profile = try Profile(plist: content, file: file)
        XCTAssertFalse(profile.certificates.isEmpty)
        XCTAssertEqual(profile.metadata.certificateSerials.count, profile.certificates.count)
        #if os(macOS)
        XCTAssertEqual(content, try Profile.decode(file), "the iPhone reader and the Mac's CMS decoder must agree")
        #endif
    }

    func testCertificateFieldsMatchTheSystemsReading() throws {
        let profile = try Profile(plist: ProfileEnvelope.open(realProfile()), file: realProfile())
        for der in profile.certificates {
            let fields = try CertificateFields(der)
            let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
            XCTAssertEqual(fields.serial, SecCertificateCopySerialNumberData(certificate, nil) as Data?)
            var name: CFString?
            XCTAssertEqual(SecCertificateCopyCommonName(certificate, &name), errSecSuccess)
            XCTAssertEqual(fields.commonName, name as String?)
            XCTAssertEqual(fields.organizationalUnit, profile.metadata.team)
            #if os(macOS)
            let values = SecCertificateCopyValues(certificate, [kSecOIDX509V1ValidityNotAfter] as CFArray, nil) as? [CFString: Any]
            let seconds = (values?[kSecOIDX509V1ValidityNotAfter] as? [CFString: Any])?[kSecPropertyKeyValue] as? Double
            XCTAssertEqual(fields.notAfter, seconds.map { Date(timeIntervalSinceReferenceDate: $0) })
            #endif
            if fields.notAfter > Date() {
                let described = try IdentityStore.describe(certificate: der)
                XCTAssertEqual(described.team, profile.metadata.team)
                XCTAssertEqual(described.notAfter, fields.notAfter)
            }
        }
    }

    func testAChangedProfileIsRefused() throws {
        let file = try realProfile()
        let content = try ProfileEnvelope.open(file)
        func flipped(at index: Int) -> Data { var copy = file; copy[index] ^= 0x01; return copy }
        let contentAt = try XCTUnwrap(file.range(of: content)).lowerBound
        let expiry = try XCTUnwrap(file.range(of: Data("<key>ExpirationDate</key>".utf8), in: contentAt..<file.count)).upperBound
        let signingTime = try XCTUnwrap(file.range(of: Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x05]))).upperBound
        for (what, index) in [("a plist byte", expiry + 8), ("the signed attributes", signingTime + 6),
                              ("the signature", file.count - 1), ("the first content byte", contentAt)] {
            XCTAssertThrowsError(try ProfileEnvelope.open(flipped(at: index)), what)
        }
        XCTAssertThrowsError(try ProfileEnvelope.open(file.dropLast()), "truncated")
        XCTAssertThrowsError(try ProfileEnvelope.open(file + Data([0])), "trailing byte")
        XCTAssertThrowsError(try ProfileEnvelope.open(content), "a bare plist isn't a profile")
    }

    func testTrustIsRequired() throws {
        let file = try realProfile()
        XCTAssertThrowsError(try ProfileEnvelope.open(file, anchors: []), "no trusted root")
        XCTAssertThrowsError(try ProfileEnvelope.open(file, now: Date(timeIntervalSince1970: 0)), "before the chain was valid")
        XCTAssertThrowsError(try ProfileEnvelope.open(file, signer: "Apple Development: Someone Else"), "a trusted signer that isn't the profile signer")
    }
}

final class IdentityStoreGateTests: XCTestCase {
    override func tearDown() { IdentityStore.resetForTests() }

    /// Once hosted code is about to load, the store refuses everything for the rest of the launch, before it
    /// touches the keychain.
    func testTheStoreIsClosedOnceHostedCodeLoads() {
        IdentityStore.resetForTests()
        XCTAssertFalse(IdentityStore.isLockedForHostedCode)
        IdentityStore.lockForHostedCode()
        XCTAssertTrue(IdentityStore.isLockedForHostedCode)
        let expected = "Signing is off while an app runs inside Continuum; it happens at the next normal launch."
        XCTAssertThrowsError(try IdentityStore.identities()) { XCTAssertEqual(($0 as? EngineError)?.message, expected) }
        XCTAssertThrowsError(try IdentityStore.signingKey(sha1: "00")) { XCTAssertEqual(($0 as? EngineError)?.message, expected) }
        XCTAssertThrowsError(try IdentityStore.importPKCS12(Data(), password: "")) { XCTAssertEqual(($0 as? EngineError)?.message, expected) }
        IdentityStore.lockForHostedCode()
        XCTAssertTrue(IdentityStore.isLockedForHostedCode, "it stays closed")
    }
}
