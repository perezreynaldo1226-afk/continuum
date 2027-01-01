import XCTest
@testable import ContinuumMacCore

// Generated offline with OpenSSL using a disposable test CA and signer. The
// CMS signature was independently verified with that CA, and the private
// keys were destroyed. This is NOT an Apple profile or a trust anchor for use
// outside these tests. Only public certificates and signed fixture bytes.
final class ProfileTrustTests: XCTestCase {
    private let root = Data(base64Encoded: "MIIDQTCCAimgAwIBAgIUDN+ng4QcqvslmPwRj0d2gQ/xndkwDQYJKoZIhvcNAQELBQAwKDEmMCQGA1UEAwwdQ29udGludXVtIFRlc3QgUm9vdCBOT1QgQVBQTEUwHhcNMjcwMTAxMDM0MzAzWhcNMzYxMjI5MDM0MzAzWjAoMSYwJAYDVQQDDB1Db250aW51dW0gVGVzdCBSb290IE5PVCBBUFBMRTCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAOsRBW0UtGL81/UKQkTjk3VHi9pdb2KAZ7manXDT4vFfLzsXwa9REqsImyb1ekPEBF/jcHA5agJm32J3MG39JjLln2o5Al01gW7Hew93fd2r0Fzy9oDxzbi6do1Nw9ZVP2dc/em38xFtXohcW9Evw8o39oSNeF6IVqafV74vBJBzb+JekTUH1OHTq138L51uS/6BfsAk5zrgOsBt4GCBn9PfHjgwT/RRZhzm5xdNy+3jJ9Wn3gBxezuGp7Pnwk6KqObiPwzr4PMYC50z9YWHCeYXqbWwSfwN3lSAU/d69dd6xaepn47VJNYwSWHu19WX+Otw29Ex66rUrtGaYdpjlN0CAwEAAaNjMGEwHQYDVR0OBBYEFBAPTNLqEBP97GTdO7bl80kieJ+fMB8GA1UdIwQYMBaAFBAPTNLqEBP97GTdO7bl80kieJ+fMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMA0GCSqGSIb3DQEBCwUAA4IBAQAbxu0myyT2rgn0aM87t+8ZnI8Sy7QRzwrHPehOcK64neWWDAF0d2FuxGb3gFsUtCMW/UYrYd8hCMfWxrTfy4X2eNSxHI0VBpo1w31jPbOLqcXm41cQsY+JyFiOQLJvtbNHVgDyaEy15RhWJWp3+0Lmmp+gGC/NmABeGYSCTv877+sVymvVAJgP7bRTme9JdgJPRK5PXDQO26B7LofuMuP1kbyleJF6M/Y7c3fjLaGO7gOy74tz/b/ackoaIzbAawwJCb7UyRNQHeWx6/9DIRDQrq9zVFwoENcCD2NPm5TEv5ALK29e6N1I+HeSvsMV9i/JdzjHxx97LNqIT+cMdXT8")!
    private let cms = Data(base64Encoded: "MIIMNAYJKoZIhvcNAQcCoIIMJTCCDCECAQExDTALBglghkgBZQMEAgEwggMqBgkqhkiG9w0BBwGgggMbBIIDFzw/eG1sIHZlcnNpb249IjEuMCIgZW5jb2Rpbmc9IlVURi04Ij8+CjwhRE9DVFlQRSBwbGlzdCBQVUJMSUMgIi0vL0FwcGxlLy9EVEQgUExJU1QgMS4wLy9FTiIgImh0dHA6Ly93d3cuYXBwbGUuY29tL0RURHMvUHJvcGVydHlMaXN0LTEuMC5kdGQiPgo8cGxpc3QgdmVyc2lvbj0iMS4wIj4KPGRpY3Q+Cgk8a2V5PkNyZWF0aW9uRGF0ZTwva2V5PgoJPGRhdGU+MjAyNi0xMi0zMVQwMzo0MzowM1o8L2RhdGU+Cgk8a2V5PkRldmVsb3BlckNlcnRpZmljYXRlczwva2V5PgoJPGFycmF5PgoJCTxkYXRhPgoJCWMzbHVkR2hsZEdsakxXUmxkaTFqWlhKMAoJCTwvZGF0YT4KCTwvYXJyYXk+Cgk8a2V5PkVudGl0bGVtZW50czwva2V5PgoJPGRpY3Q+CgkJPGtleT5hcHBsaWNhdGlvbi1pZGVudGlmaWVyPC9rZXk+CgkJPHN0cmluZz5QUkVGSVguY29tLmV4YW1wbGUuYXBwPC9zdHJpbmc+CgkJPGtleT5jb20uYXBwbGUuZGV2ZWxvcGVyLnRlYW0taWRlbnRpZmllcjwva2V5PgoJCTxzdHJpbmc+VEVBTTwvc3RyaW5nPgoJCTxrZXk+Z2V0LXRhc2stYWxsb3c8L2tleT4KCQk8dHJ1ZS8+Cgk8L2RpY3Q+Cgk8a2V5PkV4cGlyYXRpb25EYXRlPC9rZXk+Cgk8ZGF0ZT4yMDI3LTAzLTAyVDAzOjQzOjAzWjwvZGF0ZT4KCTxrZXk+UHJvdmlzaW9uZWREZXZpY2VzPC9rZXk+Cgk8YXJyYXk+CgkJPHN0cmluZz50ZXN0LWRldmljZTwvc3RyaW5nPgoJPC9hcnJheT4KCTxrZXk+VGVhbUlkZW50aWZpZXI8L2tleT4KCTxhcnJheT4KCQk8c3RyaW5nPlRFQU08L3N0cmluZz4KCTwvYXJyYXk+CjwvZGljdD4KPC9wbGlzdD4KoIIGiTCCA0AwggIooAMCAQICFGFfBHq4mW1KOWWVEbCho96D0zWAMA0GCSqGSIb3DQEBCwUAMCgxJjAkBgNVBAMMHUNvbnRpbnV1bSBUZXN0IFJvb3QgTk9UIEFQUExFMB4XDTI3MDEwMTAzNDMwM1oXDTM2MTIyOTAzNDMwM1owKjEoMCYGA1UEAwwfQ29udGludXVtIFRlc3QgU2lnbmVyIE5PVCBBUFBMRTCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAKrK0fsIcl6elyUBO3rTSEyYZMIVXIKRy9bVoJvUKtjWc9dammb9YnADB5DoqAH8tb1ABK0wz9LjVKEciYZ3qkRw26Lp3OLXwlOnXTY3OlO0fP9HVZJXklAijj9/lqwNKGllD+JqoJuzuwOqTVxSafduJyS9eE/Z/Ec7Vflh3T8f7++NwllH8qZDcNbKgyq3IQjZPzODpJbgIDpkPb6GL0VLvr6okMPeqn+uOEqFLChuesWqQkGc+ZMPuiwysHZ2RdIre+/pK+KfqTEihi3gwhMp/KaGsfGbIaX/OcjG3R+IW+sEZeP4e3iZ38nPHoUXF2ntpUpsWT54x822OMupbvUCAwEAAaNgMF4wDAYDVR0TAQH/BAIwADAOBgNVHQ8BAf8EBAMCB4AwHQYDVR0OBBYEFM5OfhBE/F7Rk+0kE7+cUunw1c+qMB8GA1UdIwQYMBaAFBAPTNLqEBP97GTdO7bl80kieJ+fMA0GCSqGSIb3DQEBCwUAA4IBAQCD5X4wHikCrJaaZG61XhmRUWCtG2m5zZHkbbMJJ5eAmnqZHn32fLOaO6QG7hRynhBKWbhlZV8f5D4LuZYf+AV5lm/wC6d2x4fhCoQhsse5okegRdp0Y6qu82rRBQHvMpN0aiXYdPSteic0og2012/1Ocy2fu+Sm9pxgXJSnbk5n+SE2o/86kkoIdC3jyT332D4dRK8jNSbk+TDveG/WkwXfZAC67ZtAZwUeTW3Luh7IUDwhszHrCIC5LyM8n1GMT0TnfJY3w/L93GvIOLWVyXqBFZjuCaH+wKb60zltFbsXu0mBdZep7rh0H4PKFUPCLYHIVwEDlsi0vfPNbrQqqFFMIIDQTCCAimgAwIBAgIUDN+ng4QcqvslmPwRj0d2gQ/xndkwDQYJKoZIhvcNAQELBQAwKDEmMCQGA1UEAwwdQ29udGludXVtIFRlc3QgUm9vdCBOT1QgQVBQTEUwHhcNMjcwMTAxMDM0MzAzWhcNMzYxMjI5MDM0MzAzWjAoMSYwJAYDVQQDDB1Db250aW51dW0gVGVzdCBSb290IE5PVCBBUFBMRTCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAOsRBW0UtGL81/UKQkTjk3VHi9pdb2KAZ7manXDT4vFfLzsXwa9REqsImyb1ekPEBF/jcHA5agJm32J3MG39JjLln2o5Al01gW7Hew93fd2r0Fzy9oDxzbi6do1Nw9ZVP2dc/em38xFtXohcW9Evw8o39oSNeF6IVqafV74vBJBzb+JekTUH1OHTq138L51uS/6BfsAk5zrgOsBt4GCBn9PfHjgwT/RRZhzm5xdNy+3jJ9Wn3gBxezuGp7Pnwk6KqObiPwzr4PMYC50z9YWHCeYXqbWwSfwN3lSAU/d69dd6xaepn47VJNYwSWHu19WX+Otw29Ex66rUrtGaYdpjlN0CAwEAAaNjMGEwHQYDVR0OBBYEFBAPTNLqEBP97GTdO7bl80kieJ+fMB8GA1UdIwQYMBaAFBAPTNLqEBP97GTdO7bl80kieJ+fMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMA0GCSqGSIb3DQEBCwUAA4IBAQAbxu0myyT2rgn0aM87t+8ZnI8Sy7QRzwrHPehOcK64neWWDAF0d2FuxGb3gFsUtCMW/UYrYd8hCMfWxrTfy4X2eNSxHI0VBpo1w31jPbOLqcXm41cQsY+JyFiOQLJvtbNHVgDyaEy15RhWJWp3+0Lmmp+gGC/NmABeGYSCTv877+sVymvVAJgP7bRTme9JdgJPRK5PXDQO26B7LofuMuP1kbyleJF6M/Y7c3fjLaGO7gOy74tz/b/ackoaIzbAawwJCb7UyRNQHeWx6/9DIRDQrq9zVFwoENcCD2NPm5TEv5ALK29e6N1I+HeSvsMV9i/JdzjHxx97LNqIT+cMdXT8MYICUDCCAkwCAQEwQDAoMSYwJAYDVQQDDB1Db250aW51dW0gVGVzdCBSb290IE5PVCBBUFBMRQIUYV8EeriZbUo5ZZURsKGj3oPTNYAwCwYJYIZIAWUDBAIBoIHkMBgGCSqGSIb3DQEJAzELBgkqhkiG9w0BBwEwHAYJKoZIhvcNAQkFMQ8XDTI3MDEwMTAzNDMwM1owLwYJKoZIhvcNAQkEMSIEIHEkWxjd60QQL21+Y9ganzTa/m3gahIF5R+3rEd975j7MHkGCSqGSIb3DQEJDzFsMGowCwYJYIZIAWUDBAEqMAsGCWCGSAFlAwQBFjALBglghkgBZQMEAQIwCgYIKoZIhvcNAwcwDgYIKoZIhvcNAwICAgCAMA0GCCqGSIb3DQMCAgFAMAcGBSsOAwIHMA0GCCqGSIb3DQMCAgEoMA0GCSqGSIb3DQEBAQUABIIBAAAXVCA0Q7n4Mpy4KPEY7TzFkg/Jy9jesSUK5VvsLs2XG6/EEUmBj1HhXdk+T6aaPMM+xSiNi6UZr5ATw+9chYpbz9hT/VlqetyziuRlI2KO77Wtw2djHEP4eohwSQ/RWwhy6VIgE6ZBGwDs0noDKl/10nTTopAm0fbXhlEKwRmKlfgulbgxzZLL40o4liPJZi+ZSRbNP97e2n9psVTFldFQj/SR0K7g4hJdhU1J37L06CxcQ+C7tZJmu2TU+j03xUNuvI2DPvAX6Fjo9EXBz8Vc/rQ79Gh+FKQb8r27B7k78m77UNCublcWCIWofzQ5DsTWWgmsyxp/t3zk4QFAX+U=")!
    private let signer = "4f9ec3d78765c1ce2cf0840168e1b3cf350684dd14c3e922cbe45de88f487458"
    private let now = Date(timeIntervalSince1970: 1798775043)
    private let device = ProfileDeviceBinding(reference: "fixture", provisioningIdentifier: "test-device")
    private let developer = "4b5b00c95e63e50ba089c52a8bbb1345d94a48fb629654f1e79df6ef44d20069"

    private func entitlements(_ allowDebug: Bool = true) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: [
            "application-identifier": "PREFIX.com.example.app",
            "com.apple.developer.team-identifier": "TEAM",
            "get-task-allow": allowDebug
        ], format: .xml, options: 0)
    }

    private func plan(_ bytes: Data, requested: Data) -> InstallPlan {
        InstallPlan(kind: .fresh, device: "fixture", appIdentifier: "com.example.app", version: "1", build: "1",
                    packageSHA256: String(repeating: "a", count: 64), signedSHA256: nil,
                    signerSHA256: developer, profiles: ["host": SigningIdentityMatcher.digest(bytes)],
                    budget: ResourceBudget(), before: nil,
                    signingPolicy: SigningPolicy(team: "TEAM", applicationIdentifier: "PREFIX.com.example.app",
                                                 entitlementsSHA256: SigningIdentityMatcher.digest(requested)))
    }

    private func check(_ bytes: Data, plan: InstallPlan, requested: Data,
                       binding: ProfileDeviceBinding? = nil, pin: String? = nil, anchor: Data? = nil,
                       date: Date? = nil) throws -> ProfileTrustReport {
        try ProfileTrustProbe.check(profile: bytes, plan: plan, requestedEntitlements: requested,
                                    device: binding ?? device,
                                    trust: ProfileTrustPolicy(anchorDER: anchor ?? root, signerSHA256: pin ?? signer),
                                    now: date ?? now)
    }

    func testRealSyntheticCMSAndReadableClaimsNeverMeanInstallEligible() throws {
        let requested = try entitlements()
        let p = plan(cms, requested: requested)
        let report = try check(cms, plan: p, requested: requested)
        XCTAssertEqual(report.profileSHA256, SigningIdentityMatcher.digest(cms))
        XCTAssertEqual(report.planDigest, p.digest)
        XCTAssertEqual(report.pinnedSignerSHA256, signer)
        XCTAssertTrue(report.outerCMSMatchedPins)
        XCTAssertTrue(report.readableClaimsMatched)
        XCTAssertFalse(report.authoritativeDERChecked)
        XCTAssertFalse(report.freshRevocationChecked)
        XCTAssertFalse(report.installEligible)
    }

    func testWrongPlanDigestOrBindingRefused() throws {
        let requested = try entitlements()
        var p = plan(cms, requested: requested)
        p.profiles["host"] = String(repeating: "d", count: 64)
        XCTAssertThrowsError(try check(cms, plan: p, requested: requested)) {
            XCTAssertEqual($0 as? ProfileTrustProblem, .wrongProfile)
        }
        p = plan(cms, requested: requested)
        XCTAssertThrowsError(try check(cms, plan: p, requested: requested,
                                       binding: ProfileDeviceBinding(reference: "other", provisioningIdentifier: "test-device"))) {
            XCTAssertEqual($0 as? ProfileTrustProblem, .wrongDeviceBinding)
        }
    }

    func testSignerPinAndNonCertificateAnchorRefused() throws {
        let requested = try entitlements(), p = plan(cms, requested: requested)
        XCTAssertThrowsError(try check(cms, plan: p, requested: requested, pin: String(repeating: "f", count: 64))) {
            XCTAssertEqual($0 as? ProfileTrustProblem, .wrongSigner)
        }
        XCTAssertThrowsError(try check(cms, plan: p, requested: requested, anchor: Data("not a certificate".utf8))) {
            XCTAssertEqual($0 as? ProfileTrustProblem, .invalidTrustPolicy)
        }
    }

    func testTamperedContentCannotPassEvenWithUpdatedPlanHash() throws {
        let requested = try entitlements()
        var altered = cms
        let range = try XCTUnwrap(altered.range(of: Data("test-device".utf8)))
        altered[range.lowerBound] ^= 1
        XCTAssertThrowsError(try check(altered, plan: plan(altered, requested: requested), requested: requested)) {
            XCTAssertEqual($0 as? ProfileTrustProblem, .invalidSignature)
        }
    }

    func testUnsignedPlistCannotPass() throws {
        let requested = try entitlements()
        XCTAssertThrowsError(try check(requested, plan: plan(requested, requested: requested), requested: requested))
    }

    func testUnlistedDeviceCertificateAndChangedEntitlementsRefused() throws {
        let requested = try entitlements()
        var p = plan(cms, requested: requested)
        XCTAssertThrowsError(try check(cms, plan: p, requested: requested,
                                       binding: ProfileDeviceBinding(reference: "fixture", provisioningIdentifier: "not-listed"))) {
            XCTAssertEqual($0 as? ProfileTrustProblem, .claimsMismatch([.device]))
        }
        p.signerSHA256 = String(repeating: "a", count: 64)
        XCTAssertThrowsError(try check(cms, plan: p, requested: requested)) {
            XCTAssertEqual($0 as? ProfileTrustProblem, .claimsMismatch([.certificate]))
        }
        let different = try entitlements(false)
        XCTAssertThrowsError(try check(cms, plan: plan(cms, requested: different), requested: different)) {
            XCTAssertEqual($0 as? ProfileTrustProblem, .claimsMismatch([.entitlements]))
        }
    }

    func testProfileExpiryRefusedDespiteValidCMSCertificate() throws {
        let requested = try entitlements()
        XCTAssertThrowsError(try check(cms, plan: plan(cms, requested: requested), requested: requested,
                                       date: now.addingTimeInterval(61 * 24 * 3600))) {
            XCTAssertEqual($0 as? ProfileTrustProblem, .claimsMismatch([.validity]))
        }
    }
}
