import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import Security

// Qualification inputs supplied independently of the candidate profile. A
// certificate included by the profile is NEVER automatically a trust anchor.
// This type deliberately contains no default Apple trust configuration.
public struct ProfileTrustPolicy: Sendable {
    public let anchorDER: Data
    public let signerSHA256: String

    public init(anchorDER: Data, signerSHA256: String) {
        self.anchorDER = anchorDER
        self.signerSHA256 = signerSHA256
    }
}

// An inventory adapter will eventually supply this mapping. The current
// qualification caller can only supply fixture evidence; no production lookup.
public struct ProfileDeviceBinding: Sendable {
    public let reference: String
    public let provisioningIdentifier: String

    public init(reference: String, provisioningIdentifier: String) {
        self.reference = reference
        self.provisioningIdentifier = provisioningIdentifier
    }
}

public enum ProfileTrustProblem: Error, Equatable, Sendable {
    case wrongProfile
    case invalidTrustPolicy
    case wrongDeviceBinding
    case malformedCMS
    case signerCount
    case wrongSigner
    case invalidSignature
    case untrustedChain
    case claimsMismatch([ProfileMismatch])
}

// This is evidence of the outer CMS and readable plist ONLY, against the
// supplied pins. It is NOT proof of Apple origin or iOS install eligibility.
// The authoritative DER profile, live device linkage, and revocation evidence
// still need independent qualification.
public struct ProfileTrustReport: Equatable, Sendable {
    public let profileSHA256: String
    public let planDigest: String
    public let pinnedAnchorSHA256: String
    public let pinnedSignerSHA256: String
    public let readableClaimsMatched = true
    public let outerCMSMatchedPins = true
    public let authoritativeDERChecked = false
    public let freshRevocationChecked = false
    public let installEligible = false
}

public enum ProfileTrustProbe {
    public static func check(profile: Data, plan: InstallPlan, requestedEntitlements: Data,
                             device: ProfileDeviceBinding, trust: ProfileTrustPolicy) throws -> ProfileTrustReport {
        try check(profile: profile, plan: plan, requestedEntitlements: requestedEntitlements,
                  device: device, trust: trust, now: Date())
    }

    // Fixed timestamp injection for fixtures, not exposed to a live signer.
    static func check(profile: Data, plan: InstallPlan, requestedEntitlements: Data,
                      device: ProfileDeviceBinding, trust: ProfileTrustPolicy, now: Date) throws -> ProfileTrustReport {
        let digest = SigningIdentityMatcher.digest(profile)
        guard !profile.isEmpty, profile.count <= 4 * 1024 * 1024,
              plan.profiles.count == 1, plan.profiles["host"] == digest
        else { throw ProfileTrustProblem.wrongProfile }
        _ = try SigningIdentityMatcher.requested(requestedEntitlements, plan: plan)
        guard let policy = plan.signingPolicy, device.reference == plan.device, !device.reference.isEmpty,
              !device.provisioningIdentifier.isEmpty else { throw ProfileTrustProblem.wrongDeviceBinding }
        guard !trust.anchorDER.isEmpty, trust.anchorDER.count <= 1024 * 1024,
              trust.signerSHA256.utf8.count == 64,
              trust.signerSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let anchor = SecCertificateCreateWithData(nil, trust.anchorDER as CFData)
        else { throw ProfileTrustProblem.invalidTrustPolicy }

        // Security.framework authenticates the enclosed CMS content; no hand-
        // written ASN.1 parser or unsigned plist-decoding fallback.
        var decoder: CMSDecoder?
        guard CMSDecoderCreate(&decoder) == errSecSuccess, let decoder else { throw ProfileTrustProblem.malformedCMS }
        let update = profile.withUnsafeBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return errSecParam }
            return CMSDecoderUpdateMessage(decoder, base, buffer.count)
        }
        guard update == errSecSuccess, CMSDecoderFinalizeMessage(decoder) == errSecSuccess else {
            throw ProfileTrustProblem.malformedCMS
        }
        var encrypted = DarwinBoolean(false)
        guard CMSDecoderIsContentEncrypted(decoder, &encrypted) == errSecSuccess, !encrypted.boolValue
        else { throw ProfileTrustProblem.malformedCMS }
        var count = 0
        guard CMSDecoderGetNumSigners(decoder, &count) == errSecSuccess, count == 1
        else { throw ProfileTrustProblem.signerCount }

        var certificate: SecCertificate?
        guard CMSDecoderCopySignerCert(decoder, 0, &certificate) == errSecSuccess,
              let certificate, SigningIdentityMatcher.digest(SecCertificateCopyData(certificate) as Data) == trust.signerSHA256
        else { throw ProfileTrustProblem.wrongSigner }

        // First obtain signature status and a trust object WITHOUT applying
        // default system trust. Constrain that object before evaluating it.
        var status: CMSSignerStatus = .unsigned
        var chain: SecTrust?
        guard CMSDecoderCopySignerStatus(decoder, 0, SecPolicyCreateBasicX509(), false, &status, &chain, nil) == errSecSuccess,
              status == .valid, let chain else { throw ProfileTrustProblem.invalidSignature }
        guard SecTrustSetAnchorCertificates(chain, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(chain, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(chain, false) == errSecSuccess,
              SecTrustSetVerifyDate(chain, now as CFDate) == errSecSuccess,
              SecTrustEvaluateWithError(chain, nil),
              let certificates = SecTrustCopyCertificateChain(chain) as? [SecCertificate],
              let first = certificates.first, let last = certificates.last,
              SigningIdentityMatcher.digest(SecCertificateCopyData(first) as Data) == trust.signerSHA256,
              (SecCertificateCopyData(last) as Data) == trust.anchorDER
        else { throw ProfileTrustProblem.untrustedChain }

        var content: CFData?
        guard CMSDecoderCopyContent(decoder, &content) == errSecSuccess, let content,
              CFDataGetLength(content) <= 4 * 1024 * 1024 else { throw ProfileTrustProblem.malformedCMS }
        let claims = try ProfileClaims.readDecodedPayload(content as Data)
        let expectation = ProfileExpectation(team: policy.team, applicationIdentifier: policy.applicationIdentifier,
            device: device.provisioningIdentifier, certificateSHA256: plan.signerSHA256,
            requestedEntitlements: requestedEntitlements)
        let mismatches = claims.mismatches(for: expectation, now: now, minimumValidity: 24 * 3600)
        guard mismatches.isEmpty else { throw ProfileTrustProblem.claimsMismatch(mismatches) }
        return ProfileTrustReport(profileSHA256: digest, planDigest: plan.digest,
                                  pinnedAnchorSHA256: SigningIdentityMatcher.digest(trust.anchorDER),
                                  pinnedSignerSHA256: trust.signerSHA256)
    }
}
