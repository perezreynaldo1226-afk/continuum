import AccountEngine
@testable import AppleSignIn
import ContinuumCore
import XCTest

/// A stand-in for Apple's developer services, with one free team, one iPhone and the App IDs given.
final class FakePortal: PortalHTTPTransport, @unchecked Sendable {
    let team = "TEAM000001", udid = "00008110-000A1B2C3D4E5F60"
    var appIDs: [String]
    var deviceRegistered = true
    var certificateBytes = Data([1, 2, 3])
    var malformedIDs = false
    var profileIdentifier: String?     // what the profile claims; the asked-for App ID by default
    var expired = false
    var addFails = false
    private(set) var calls = [(endpoint: String, body: [String: Any], headers: [String: String])]()
    private let lock = NSLock()
    let signIn = FakeApple(factor: .devices)

    init(appIDs: [String]) { self.appIDs = appIDs }

    func endpoints() -> [String] { lock.withLock { calls.map(\.endpoint) } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        if url.host == "gsa.apple.com" { return try await signIn.send(request) }
        return try lock.withLock {
            XCTAssertEqual(url.host, "developerservices2.apple.com")
            let endpoint = url.lastPathComponent.replacingOccurrences(of: ".action", with: "")
            let body = try PropertyListSerialization.propertyList(from: request.httpBody!, format: nil) as! [String: Any]
            calls.append((endpoint, body, request.allHTTPHeaderFields ?? [:]))
            func reply(_ d: [String: Any]) -> (Data, HTTPURLResponse) {
                (try! PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if expired { return reply(["resultCode": 1100, "userString": "Your session has expired."]) }
            switch endpoint {
            case "listTeams": return reply(["resultCode": 0, "teams": [["teamId": team, "name": "Owner", "type": "Individual", "memberships": [["name": "Xcode Free Provisioning Program"]]]]])
            case "listDevices": return reply(["resultCode": 0, "devices": deviceRegistered ? [["deviceId": "D1", "deviceNumber": udid, "name": "iPhone"]] : []])
            case "listAppIds":
                if malformedIDs { return reply(["resultCode": 0]) }
                return reply(["resultCode": 0, "appIds": appIDs.enumerated().map { ["appIdId": "A\($0.offset)", "identifier": $0.element, "name": "App"] }])
            case "addAppId":
                if addFails { throw URLError(.networkConnectionLost) }
                let identifier = body["identifier"] as! String
                appIDs.append(identifier)
                return reply(["resultCode": 0, "appId": ["appIdId": "A\(appIDs.count - 1)", "identifier": identifier, "name": body["name"]!]])
            case "downloadTeamProvisioningProfile":
                let index = Int((body["appIdId"] as! String).dropFirst())!
                return reply(["resultCode": 0, "provisioningProfile": ["encodedProfile": Self.profile(team: team, identifier: profileIdentifier ?? appIDs[index], udid: udid)]])
            case "listAllDevelopmentCerts": return reply(["resultCode": 0, "certificates": [["serialNumber": "5A", "name": "Apple Development: Owner", "machineName": "Mac", "certContent": certificateBytes]]])
            default: return reply(["resultCode": 9999])
            }
        }
    }

    /// Something shaped like a profile: envelope bytes around the property list.
    static func profile(team: String, identifier: String, udid: String) -> Data {
        let plist: [String: Any] = ["TeamIdentifier": [team], "UUID": "11111111-2222-3333-4444-555555555555",
                                    "ExpirationDate": Date(timeIntervalSince1970: 1_800_000_000), "ProvisionedDevices": [udid],
                                    "Entitlements": ["application-identifier": "\(team).\(identifier)", "get-task-allow": true], "DeveloperCertificates": [Data]()]
        return Data([0x30, 0x80, 0x06, 0x09]) + (try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)) + Data([0xA0, 0x00])
    }
}

final class AppleDeveloperServicesTests: XCTestCase {
    let session = AppleDeveloperSession(accountID: "000123-10-abc", token: "developer-token", expires: nil, name: "Owner")
    let identifier = "org.continuum.next.TEAM000001"

    func services(_ portal: FakePortal) -> AppleDeveloperServices { AppleDeveloperServices(session: session, transport: portal, server: FakeServer()) }
    func consent(_ identifier: String) -> AccountMutationConsent {
        AccountMutationConsent(action: .registerAppID, summary: "Make the App ID \(identifier)", ownerConfirmed: true, confirmedAt: Date())
    }

    func testBootstrapSnapshotRequiresExactCertificateDeviceAndCompleteIDs() async throws {
        let portal = FakePortal(appIDs: [identifier])
        let s = services(portal)
        let snapshot = try await s.bootstrapSnapshot(team: portal.team, certificateDER: portal.certificateBytes, deviceUDID: portal.udid)
        XCTAssertEqual(snapshot.identifiers, [identifier])
        XCTAssertEqual(snapshot.remaining, 9)
        await assertProblem(AccountError.portalUnusable) {
            _ = try await s.bootstrapSnapshot(team: portal.team, certificateDER: Data([9]), deviceUDID: portal.udid)
        }
        portal.deviceRegistered = false
        await assertProblem(AccountError.portalUnusable) {
            _ = try await s.bootstrapSnapshot(team: portal.team, certificateDER: portal.certificateBytes, deviceUDID: portal.udid)
        }
        portal.deviceRegistered = true; portal.malformedIDs = true
        await assertProblem(AccountError.portalUnusable) {
            _ = try await s.bootstrapSnapshot(team: portal.team, certificateDER: portal.certificateBytes, deviceUDID: portal.udid)
        }
        portal.malformedIDs = false; portal.appIDs = [identifier, identifier]
        await assertProblem(AccountError.portalUnusable) {
            _ = try await s.bootstrapSnapshot(team: portal.team, certificateDER: portal.certificateBytes, deviceUDID: portal.udid)
        }
        XCTAssertFalse(portal.endpoints().contains("addAppId"))
        XCTAssertFalse(portal.endpoints().contains("downloadTeamProvisioningProfile"))
    }

    func testAnExistingAppIDsProfileIsFetchedAndChecked() async throws {
        let portal = FakePortal(appIDs: ["other.app", identifier])
        let fetched = try await services(portal).profile(team: portal.team, identifier: identifier, deviceUDID: portal.udid, consent: nil)
        XCTAssertFalse(fetched.madeAppID)
        XCTAssertEqual(fetched.metadata.applicationIdentifier, "TEAM000001.\(identifier)")
        XCTAssertEqual(fetched.metadata.deviceCount, 1)
        XCTAssertEqual(fetched.metadata.entitlementKeys, ["application-identifier", "get-task-allow"])
        XCTAssertEqual(portal.endpoints(), ["listDevices", "listAppIds", "downloadTeamProvisioningProfile"])
        let download = portal.calls.last!
        XCTAssertEqual(download.body["appIdId"] as? String, "A1")
        XCTAssertEqual(download.body["teamId"] as? String, portal.team)
        XCTAssertEqual(download.body["clientId"] as? String, "XABBG36SBA")
        XCTAssertEqual(download.body["protocolVersion"] as? String, "QH65B2")
        XCTAssertEqual(download.headers["X-Apple-GS-Token"], "developer-token")
        XCTAssertEqual(download.headers["X-Apple-I-Identity-Id"], "000123-10-abc")
        XCTAssertEqual(download.headers["X-Apple-I-MD-M"], "machine")
    }

    func testTeamsAreReadAndTheFreeOneIsKnown() async throws {
        let portal = FakePortal(appIDs: [])
        let teams = try await services(portal).teams()
        XCTAssertEqual(teams, [AppleTeam(id: portal.team, name: "Owner", isFree: true)])
    }

    func testAMissingAppIDIsMadeOnlyWithConsentForThatIdentifierAndOnlyOnce() async throws {
        let portal = FakePortal(appIDs: [])
        let s = services(portal)
        await assertProblem(DeveloperServicesProblem.appIDMissing(identifier)) {
            _ = try await s.profile(team: portal.team, identifier: self.identifier, deviceUDID: portal.udid, consent: nil)
        }
        await assertProblem(AccountError.consentRequired(.registerAppID)) {
            _ = try await s.profile(team: portal.team, identifier: self.identifier, deviceUDID: portal.udid, consent: self.consent("org.other"))
        }
        XCTAssertFalse(portal.endpoints().contains("addAppId"))
        let fetched = try await s.profile(team: portal.team, identifier: identifier, deviceUDID: portal.udid, consent: consent(identifier))
        XCTAssertTrue(fetched.madeAppID)
        XCTAssertEqual(portal.endpoints().filter { $0 == "addAppId" }.count, 1)
        XCTAssertEqual(portal.calls.first { $0.endpoint == "addAppId" }?.body["name"] as? String, "Continuum TEAM000001")
    }

    func testALostAnswerToAChangeIsUnknownAndNotSentAgain() async throws {
        let portal = FakePortal(appIDs: []); portal.addFails = true
        await assertProblem(DeveloperServicesProblem.unknownOutcome("make the App ID \(identifier)")) {
            _ = try await self.services(portal).profile(team: portal.team, identifier: self.identifier, deviceUDID: portal.udid, consent: self.consent(self.identifier))
        }
        XCTAssertEqual(portal.endpoints().filter { $0 == "addAppId" }.count, 1)
    }

    func testRefusals() async throws {
        let unregistered = FakePortal(appIDs: [identifier]); unregistered.deviceRegistered = false
        await assertProblem(DeveloperServicesProblem.deviceNotRegistered) {
            _ = try await self.services(unregistered).profile(team: unregistered.team, identifier: self.identifier, deviceUDID: unregistered.udid, consent: nil)
        }
        XCTAssertEqual(unregistered.endpoints(), ["listDevices"], "nothing else is asked, and the device isn't registered by Continuum")
        let wrong = FakePortal(appIDs: [identifier]); wrong.profileIdentifier = "org.someone.else"
        await assertProblem(DeveloperServicesProblem.profileMismatch("another app")) {
            _ = try await self.services(wrong).profile(team: wrong.team, identifier: self.identifier, deviceUDID: wrong.udid, consent: nil)
        }
        let ended = FakePortal(appIDs: []); ended.expired = true
        await assertProblem(DeveloperServicesProblem.sessionEnded) { _ = try await self.services(ended).teams() }
    }

    func testAppIDNamesAreLettersDigitsAndSpaces() {
        XCTAssertEqual(AppleDeveloperServices.appIDName("Continuum — Next! 2"), "Continuum Next 2")
        XCTAssertEqual(AppleDeveloperServices.appIDName("—"), "Continuum App")
    }

    func testTheRealSentinelProfileReads() throws {
        guard let path = ProcessInfo.processInfo.environment["CONTINUUM_TEST_PROFILE"] else { throw XCTSkip("set CONTINUUM_TEST_PROFILE") }
        let file = try Data(contentsOf: URL(fileURLWithPath: path))
        let p = try XCTUnwrap(ProfileReading.plist(file))
        let team = try XCTUnwrap((p["TeamIdentifier"] as? [String])?.first)
        let appID = try XCTUnwrap((p["Entitlements"] as? [String: Any])?["application-identifier"] as? String)
        let device = try XCTUnwrap((p["ProvisionedDevices"] as? [String])?.first)
        let metadata = try ProfileReading.metadata(file, team: team, identifier: String(appID.dropFirst(team.count + 1)), deviceUDID: device)
        XCTAssertEqual(metadata.certificateSerials.count, (p["DeveloperCertificates"] as? [Data])?.count)
        XCTAssertFalse(metadata.certificateSerials.contains(""))
        XCTAssertThrowsError(try ProfileReading.metadata(file, team: team, identifier: "org.other", deviceUDID: device))
        XCTAssertThrowsError(try ProfileReading.metadata(file, team: team, identifier: String(appID.dropFirst(team.count + 1)), deviceUDID: "0000"))
    }

    func assertProblem<E: Error & Equatable>(_ expected: E, line: UInt = #line, _ body: @escaping () async throws -> Void) async {
        do { try await body(); XCTFail("no problem", line: line) } catch { XCTAssertEqual(error as? E, expected, "\(error)", line: line) }
    }
}

final class AppleAccountPortalTests: XCTestCase {
    func testTheEngineSignsInWithACodeAndGetsAProfileWithoutSeeingTheToken() async throws {
        let portal = FakePortal(appIDs: ["org.continuum.next.sentinel.TEAM000001"])
        let password = portal.signIn.password
        let client = AppleAccountPortal(transport: portal, server: FakeServer()) { _ in password }
        let account = AccountRef(id: portal.signIn.account, displayLabel: "Owner")
        let yes = { (a: AccountMutationAction) in AccountMutationConsent(action: a, summary: "ok", ownerConfirmed: true, confirmedAt: Date()) }
        do { _ = try await client.signIn(account: account, consent: AccountMutationConsent(action: .signIn, summary: "", ownerConfirmed: false, confirmedAt: Date()), at: Date()); XCTFail() }
        catch { XCTAssertEqual(error as? AccountError, .consentRequired(.signIn)) }
        guard case .twoFactorRequired(let challenge) = try await client.signIn(account: account, consent: yes(.signIn), at: Date()) else { return XCTFail() }
        do { _ = try await client.submitTwoFactor(challengeID: challenge, code: "000000", at: Date()); XCTFail() }
        catch { XCTAssertEqual(error as? AccountError, .twoFactorRequired, "a wrong code asks again") }
        let session = try await client.submitTwoFactor(challengeID: challenge, code: portal.signIn.code, at: Date())
        XCTAssertNotEqual(session.sessionID, "developer-token")
        XCTAssertFalse(String(describing: session).contains("developer-token"))
        let teams = try await client.fetchTeams(session: session)
        XCTAssertEqual(teams.map(\.isFreeAccount), [true])
        let snapshot = try await client.fetchPortalSnapshot(session: session, team: portal.team, at: Date())
        XCTAssertEqual(snapshot.remaining, 9)
        let metadata = try await client.fetchProfile(session: session, team: portal.team, installedIdentifier: "org.continuum.next.sentinel.TEAM000001",
                                                     devices: [DeviceRecord.ID(portal.udid)], consent: yes(.provisionProfile))
        let file = await client.profileFile(uuid: metadata.uuid)
        XCTAssertNotNil(file)
        let before = portal.endpoints().count
        do { try await client.revokeCertificate(session: session, team: portal.team, serial: "5A", consent: yes(.revokeCertificate)); XCTFail() } catch {}
        do { _ = try await client.requestCertificate(session: session, team: portal.team, keyReference: "k", consent: yes(.createCertificate)); XCTFail() } catch {}
        XCTAssertEqual(portal.endpoints().count, before, "nothing about certificates is ever sent")
        await client.signOut(session)
        do { _ = try await client.fetchTeams(session: session); XCTFail() } catch { XCTAssertEqual(error as? AccountError, .sessionExpired) }
    }

    func testSessionStorePersistsRestoresAndDeletesOnSignOut() async throws {
        let portal = FakePortal(appIDs: ["org.continuum.next.sentinel.TEAM000001"])
        let password = portal.signIn.password
        let store = InMemoryAppleSessionStore()
        let account = AccountRef(id: portal.signIn.account, displayLabel: "Owner")
        let yes = AccountMutationConsent(action: .signIn, summary: "ok", ownerConfirmed: true, confirmedAt: Date())

        let client1 = AppleAccountPortal(transport: portal, server: FakeServer(), sessionStore: store) { _ in password }
        guard case .twoFactorRequired(let challenge) = try await client1.signIn(account: account, consent: yes, at: Date()) else { return XCTFail() }
        _ = try await client1.submitTwoFactor(challengeID: challenge, code: portal.signIn.code, at: Date())

        // Fresh portal instance (simulating app relaunch) restores the persisted session.
        let client2 = AppleAccountPortal(transport: portal, server: FakeServer(), sessionStore: store) { _ in password }
        let restored = try await client2.restoreSession(account: account, at: Date())
        let session = try XCTUnwrap(restored)
        let teams = try await client2.fetchTeams(session: session)
        XCTAssertEqual(teams.map(\.id), [portal.team])

        // Signing out deletes the stored session.
        await client2.signOut(session)
        let afterSignOut = try await client2.restoreSession(account: account, at: Date())
        XCTAssertNil(afterSignOut)
    }
}
