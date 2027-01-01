import XCTest
@testable import ContinuumMacCore

final class SigningIdentityTests: XCTestCase {
    private let fixtureLeaf = Data("synthetic leaf bytes, not a certificate".utf8)
    private let entitlements: [String: Any] = [
        "application-identifier": "PREFIX.com.example.app",
        "com.apple.developer.team-identifier": "TEAM",
        "get-task-allow": true,
        "keychain-access-groups": ["PREFIX.com.example.app"],
        "nested": ["values": [1, 2]]
    ]
    private func plist(_ dictionary: [String: Any], format: PropertyListSerialization.PropertyListFormat = .xml) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: dictionary, format: format, options: 0)
    }
    private func plan(_ data: Data) -> InstallPlan {
        InstallPlan(kind: .fresh, device: "fixture", appIdentifier: "com.example.app", version: "1", build: "1",
                    packageSHA256: String(repeating: "a", count: 64), signedSHA256: String(repeating: "b", count: 64),
                    signerSHA256: SigningIdentityMatcher.digest(fixtureLeaf), profiles: ["host": String(repeating: "c", count: 64)],
                    budget: ResourceBudget(), before: nil,
                    signingPolicy: SigningPolicy(team: "TEAM", applicationIdentifier: "PREFIX.com.example.app",
                                                 entitlementsSHA256: SigningIdentityMatcher.digest(data)))
    }
    private func claims(_ bytes: Data, identifier: String = "com.example.app", team: String? = "TEAM",
                        adhoc: Bool = false, cms: Bool = true, hashes: [String] = ["one"]) -> SignatureClaims {
        SignatureClaims(identifier: identifier, teamID: team, adhoc: adhoc, hasCMS: cms,
                        cdhashes: hashes, entitlements: bytes, entitlementKeys: [])
    }
    private var display: Data { Data("Identifier=com.example.app\nTeamIdentifier=TEAM\n".utf8) }

    func testPolicyDigestCoversEveryFieldAndLegacyPlanOmitsNil() throws {
        let data = try plist(entitlements), p = plan(data)
        var legacy = p; legacy.signingPolicy = nil
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(legacy)
        let dictionary = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(dictionary["signingPolicy"])
        XCTAssertEqual(try JSONDecoder().decode(InstallPlan.self, from: encoded).digest, legacy.digest)
        XCTAssertNotEqual(legacy.digest, p.digest)
        for policy in [
            SigningPolicy(team: "OTHER", applicationIdentifier: "PREFIX.com.example.app", entitlementsSHA256: SigningIdentityMatcher.digest(data)),
            SigningPolicy(team: "TEAM", applicationIdentifier: "OTHER.com.example.app", entitlementsSHA256: SigningIdentityMatcher.digest(data)),
            SigningPolicy(team: "TEAM", applicationIdentifier: "PREFIX.com.example.app", entitlementsSHA256: String(repeating: "0", count: 64))
        ] {
            var changed = p; changed.signingPolicy = policy
            XCTAssertNotEqual(changed.digest, p.digest)
        }
    }

    func testMissingOrChangedPolicyRefusedBeforeVerification() throws {
        let data = try plist(entitlements), p = plan(data)
        var legacy = p; legacy.signingPolicy = nil
        XCTAssertThrowsError(try SigningIdentityMatcher.requested(data, plan: legacy)) {
            XCTAssertEqual($0 as? SigningIdentityProblem, .missingPolicy)
        }
        let alternate = try plist(entitlements, format: .binary)
        XCTAssertThrowsError(try SigningIdentityMatcher.requested(alternate, plan: p)) {
            XCTAssertEqual($0 as? SigningIdentityProblem, .invalidPolicy)
        }
        XCTAssertThrowsError(try StagedCodeCheck.probeIdentity(candidate: Data(), plan: legacy, requestedEntitlements: data)) {
            XCTAssertEqual($0 as? SigningIdentityProblem, .missingPolicy)
        }
    }

    func testTypedComparisonRefusesBoolNumberSubstitutionAndArrayReorder() throws {
        XCTAssertFalse(EntitlementPlist.equal(true, 1))
        XCTAssertFalse(EntitlementPlist.equal(false, 0))
        XCTAssertFalse(EntitlementPlist.equal(["a", "b"], ["b", "a"]))
        XCTAssertTrue(EntitlementPlist.equal(["one": true, "two": ["a", "b"]] as [String: Any], ["two": ["a", "b"], "one": true] as [String: Any]))
    }

    func testPositiveSyntheticMatcherAcrossPlistFormats() throws {
        let data = try plist(entitlements), actual = try plist(entitlements, format: .binary), p = plan(data)
        try SigningIdentityMatcher.matchClaims(claims(actual), plan: p, requested: data)
        try SigningIdentityMatcher.matchSystem(display: display, entitlements: actual, leafDER: fixtureLeaf, plan: p, requested: data)
    }

    func testWrongTeamIdentifierAndNonCMSOrMultipleSlicesRefused() throws {
        let data = try plist(entitlements), p = plan(data)
        for (evidence, problem) in [
            (claims(data, identifier: "wrong"), SigningIdentityProblem.wrongIdentifier),
            (claims(data, team: "OTHER"), .wrongTeam),
            (claims(data, adhoc: true), .missingSignatureEvidence),
            (claims(data, cms: false), .missingSignatureEvidence),
            (claims(data, hashes: ["one", "two"]), .missingSignatureEvidence)
        ] {
            XCTAssertThrowsError(try SigningIdentityMatcher.matchClaims(evidence, plan: p, requested: data)) {
                XCTAssertEqual($0 as? SigningIdentityProblem, problem)
            }
        }
    }

    func testAddedRemovedAndModifiedEntitlementsRefusedByBothViews() throws {
        let data = try plist(entitlements), p = plan(data)
        var extra = entitlements; extra["extra"] = true
        var missing = entitlements; missing.removeValue(forKey: "get-task-allow")
        var changed = entitlements; changed["get-task-allow"] = 1
        var nested = entitlements; nested["nested"] = ["values": [2, 1]]
        for variant in [extra, missing, changed, nested] {
            let actual = try plist(variant)
            XCTAssertThrowsError(try SigningIdentityMatcher.matchClaims(claims(actual), plan: p, requested: data)) {
                XCTAssertEqual($0 as? SigningIdentityProblem, .wrongEntitlements)
            }
            XCTAssertThrowsError(try SigningIdentityMatcher.matchSystem(display: display, entitlements: actual, leafDER: fixtureLeaf, plan: p, requested: data)) {
                XCTAssertEqual($0 as? SigningIdentityProblem, .wrongEntitlements)
            }
        }
    }

    func testWrongLeafAndDuplicateSystemMetadataRefused() throws {
        let data = try plist(entitlements), p = plan(data)
        XCTAssertThrowsError(try SigningIdentityMatcher.matchSystem(display: display, entitlements: data, leafDER: Data("other".utf8), plan: p, requested: data)) {
            XCTAssertEqual($0 as? SigningIdentityProblem, .wrongCertificate)
        }
        let duplicate = display + Data("Identifier=com.example.app\n".utf8)
        XCTAssertThrowsError(try SigningIdentityMatcher.matchSystem(display: duplicate, entitlements: data, leafDER: fixtureLeaf, plan: p, requested: data)) {
            XCTAssertEqual($0 as? SigningIdentityProblem, .wrongIdentifier)
        }
        let wrong = Data("Identifier=com.example.app\nTeamIdentifier=OTHER\n".utf8)
        XCTAssertThrowsError(try SigningIdentityMatcher.matchSystem(display: wrong, entitlements: data, leafDER: fixtureLeaf, plan: p, requested: data)) {
            XCTAssertEqual($0 as? SigningIdentityProblem, .wrongTeam)
        }
    }

    func testVerifierRefusesNonArm64BeforeTool() throws {
        let data = try plist(entitlements), p = plan(data)
        XCTAssertThrowsError(try StagedIdentityVerifier.verify(app: URL(fileURLWithPath: "/invalid/fixture.app"), program: Data(), plan: p, requested: data) { _ in
            XCTFail("tool called"); return .couldNotStart
        }) { XCTAssertEqual($0 as? SigningIdentityProblem, .unsupportedExecutable) }
    }
}
