// Opens a provisioning profile's CMS envelope without the Mac-only CMS decoder, so the iPhone can read the profile it
// was installed with and the ones it is given. The content is returned only if the envelope is exactly one signer,
// that signer's signed attributes carry the content's digest, its signature over those attributes verifies with its
// certificate, and that certificate chains to a trusted Apple root and is Apple's provisioning-profile signer.

import ContinuumCore
import ContinuumPackage
import CryptoKit
import Foundation
import Security

enum ProfileEnvelope {
    static let signedDataOID = "1.2.840.113549.1.7.2", dataOID = "1.2.840.113549.1.7.1"
    static let contentTypeOID = "1.2.840.113549.1.9.3", messageDigestOID = "1.2.840.113549.1.9.4"
    static let sha1OID = "1.3.14.3.2.26", sha256OID = "2.16.840.1.101.3.4.2.1"
    static let rsaOID = "1.2.840.113549.1.1.1", sha1RSAOID = "1.2.840.113549.1.1.5", sha256RSAOID = "1.2.840.113549.1.1.11"
    /// The common name Apple gives the certificate that signs provisioning profiles.
    static let signerName = "Apple iPhone OS Provisioning Profile Signing"

    static func refuse(_ why: String) -> EngineError { EngineError(.signing, .profile, "The profile's signature isn't valid: \(why).") }

    /// The profile's plist, once its envelope and Apple's signature check out. `now` is when the chain must be valid;
    /// `anchors` replaces the system's trusted roots, and `signer` the required signer name (tests only).
    static func open(_ file: Data, now: Date = Date(), anchors: [SecCertificate]? = nil, signer expectedSigner: String = signerName) throws -> Data {
        let (content, signer, certificates) = try verifiedContent(file)
        guard let leaf = SecCertificateCreateWithData(nil, signer as CFData) else { throw refuse("the signer certificate is unreadable") }
        let fields = try CertificateFields(signer)
        guard fields.commonName == expectedSigner else { throw refuse("it isn't signed by Apple's profile signer") }
        let others = certificates.filter { $0 != signer }.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates([leaf] + others as CFArray, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
              let trust else { throw refuse("its certificate chain can't be checked") }
        if let anchors {
            SecTrustSetAnchorCertificates(trust, anchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
        }
        SecTrustSetVerifyDate(trust, now as CFDate)
        SecTrustSetNetworkFetchAllowed(trust, false)
        var error: CFError?
        guard SecTrustEvaluateWithError(trust, &error) else { throw refuse("its certificate chain isn't trusted") }
        return content
    }

    /// The content, the signer's certificate and all certificates, after the envelope's own signature checks
    /// (digest and signature), before any decision about who the signer is.
    /// `detached`: the content, for an envelope that signs content kept elsewhere (a code signature signs its
    /// CodeDirectory); the envelope must then carry none. Without it, the envelope must carry its content.
    static func verifiedContent(_ file: Data, detached: Data? = nil) throws -> (content: Data, signer: Data, certificates: [Data]) {
        func structure(_ why: String) -> EngineError { refuse(why) }
        let info: [DER]
        do { info = try DER.parse(file).children(of: DER.sequence, minimum: 2) } catch { throw structure("it isn't a CMS envelope") }
        guard info.count == 2, (try? info[0].objectIdentifier()) == signedDataOID, info[1].tag == DER.context(0) else {
            throw structure("it isn't signed data")
        }
        do {
            let wrapper = try info[1].children()
            guard wrapper.count == 1 else { throw structure("the signed data is wrapped oddly") }
            let signed = try wrapper[0].children(of: DER.sequence, minimum: 4)
            // version, digestAlgorithms, encapContentInfo, [0] certificates, ([1] crls), signerInfos
            let encapsulated = try signed[2].children(of: DER.sequence, minimum: 1)
            let content: Data
            if let detached {
                guard encapsulated.count == 1, try encapsulated[0].objectIdentifier() == dataOID else {
                    throw structure("the content isn't detached plain data")
                }
                content = detached
            } else {
                guard encapsulated.count == 2, try encapsulated[0].objectIdentifier() == dataOID, encapsulated[1].tag == DER.context(0) else {
                    throw structure("the content isn't plain data")
                }
                let octets = try encapsulated[1].children()
                guard octets.count == 1, octets[0].tag == DER.octetString else { throw structure("the content isn't one octet string") }
                content = octets[0].content
            }

            guard let certificateSet = signed.first(where: { $0.tag == DER.context(0) }) else { throw structure("no certificates") }
            let certificates = try certificateSet.children().map { element -> Data in
                guard element.tag == DER.sequence else { throw structure("a certificate entry isn't a certificate") }
                return element.encoded
            }
            guard let last = signed.last else { throw structure("no signer") }
            let signers = try last.children(of: DER.set)
            guard signers.count == 1 else { throw structure("there isn't exactly one signer") }
            let signerInfo = try signers[0].children(of: DER.sequence, minimum: 5)
            // version 1, issuerAndSerialNumber, digestAlgorithm, [0] signedAttrs, signatureAlgorithm, signature
            guard signerInfo[0].content == Data([1]), signerInfo[1].tag == DER.sequence,
                  signerInfo.count == 6, signerInfo[3].tag == DER.context(0) else { throw structure("the signer isn't in the expected form") }
            // issuerAndSerialNumber: the issuer name and serial of exactly one included certificate.
            let identifier = signerInfo[1].content
            let matching = try certificates.filter { try CertificateFields($0).issuerAndSerial == identifier }
            guard matching.count == 1, let signer = matching.first else { throw structure("the signer's certificate isn't included once") }

            let digestAlgorithm = try signerInfo[2].children(of: DER.sequence, minimum: 1)[0].objectIdentifier()
            let signedAttributes = signerInfo[3]
            var contentType: String?, digest: Data?
            for attribute in try signedAttributes.children() {
                let pair = try attribute.children(of: DER.sequence, minimum: 2)
                let values = try pair[1].children(of: DER.set)
                switch try pair[0].objectIdentifier() {
                case contentTypeOID:
                    guard contentType == nil, values.count == 1 else { throw structure("the content type is given twice") }
                    contentType = try values[0].objectIdentifier()
                case messageDigestOID:
                    guard digest == nil, values.count == 1, values[0].tag == DER.octetString else { throw structure("the digest is given twice") }
                    digest = values[0].content
                default:
                    continue
                }
            }
            guard contentType == dataOID else { throw structure("the signed content type isn't data") }
            let actual: Data
            switch digestAlgorithm {
            case sha1OID: actual = Data(Insecure.SHA1.hash(data: content))
            case sha256OID: actual = Data(SHA256.hash(data: content))
            default: throw structure("the digest algorithm isn't supported")
            }
            guard digest == actual else { throw structure("the content doesn't match its signed digest") }

            let signatureAlgorithm = try signerInfo[4].children(of: DER.sequence, minimum: 1)[0].objectIdentifier()
            let algorithm: SecKeyAlgorithm
            switch (signatureAlgorithm, digestAlgorithm) {
            case (rsaOID, sha1OID), (sha1RSAOID, sha1OID): algorithm = .rsaSignatureMessagePKCS1v15SHA1
            case (rsaOID, sha256OID), (sha256RSAOID, sha256OID): algorithm = .rsaSignatureMessagePKCS1v15SHA256
            default: throw structure("the signature algorithm isn't supported")
            }
            guard signerInfo[5].tag == DER.octetString else { throw structure("the signature isn't an octet string") }
            // The signature covers the attributes encoded as a SET, not with their [0] tag.
            var attributes = signedAttributes.encoded
            attributes[attributes.startIndex] = DER.set
            guard let certificate = SecCertificateCreateWithData(nil, signer as CFData), let key = SecCertificateCopyKey(certificate) else {
                throw structure("the signer's key can't be read")
            }
            guard SecKeyVerifySignature(key, algorithm, attributes as CFData, signerInfo[5].content as CFData, nil) else {
                throw structure("the signature doesn't verify")
            }
            return (content, signer, certificates)
        } catch let error as EngineError {
            throw error
        } catch {
            throw structure("it is malformed")
        }
    }
}
