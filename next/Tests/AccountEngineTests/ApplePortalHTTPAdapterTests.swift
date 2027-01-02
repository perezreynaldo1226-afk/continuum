import AccountEngine
import ContinuumCore
import Foundation
import XCTest

private actor MockPortalHTTPTransport: PortalHTTPTransport {
    enum Behavior: @unchecked Sendable {
        case plist([String: Any], status: Int = 200)
        case error(Error)
    }

    private var queued: [Behavior] = []
    private(set) var recordedRequests: [URLRequest] = []

    func enqueue(_ behavior: Behavior) {
        queued.append(behavior)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        recordedRequests.append(request)
        guard !queued.isEmpty else {
            throw URLError(.badServerResponse)
        }
        let next = queued.removeFirst()
        switch next {
        case .error(let err):
            throw err
        case .plist(let dict, let status):
            let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (data, response)
        }
    }
}

final class ApplePortalHTTPAdapterTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("continuum-portal-http-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeConsent(_ action: AccountMutationAction) -> AccountMutationConsent {
        AccountMutationConsent(
            action: action,
            summary: "Adapter test \(action.rawValue)",
            ownerConfirmed: true,
            confirmedAt: Self.now
        )
    }

    func testEndpointAllowlistRejectsHTTPAndUntrustedHosts() throws {
        let insecure = PortalEndpointConfiguration(baseURL: URL(string: "http://developerservices2.apple.com/services/QH65B2")!)
        XCTAssertThrowsError(try insecure.validatedURL(path: "listTeams.action")) { err in
            XCTAssertEqual(err as? AccountError, .portalUnusable)
        }

        let untrusted = PortalEndpointConfiguration(baseURL: URL(string: "https://evil.example.com/services")!)
        XCTAssertThrowsError(try untrusted.validatedURL(path: "listTeams.action")) { err in
            XCTAssertEqual(err as? AccountError, .portalUnusable)
        }
    }

    func testHTTPAdapterSpeaksXMLPlistAndMapsPortalResultCodesAndUncertainTimeouts() async throws {
        let dir = try makeTempDir()
        let ledger = AccountLedgerStore(fileURL: dir.appendingPathComponent("account.json"))
        let transport = MockPortalHTTPTransport()
        let client = ApplePortalHTTPClient(transport: transport)
        let engine = AccountEngine(portalClient: client, ledger: ledger)

        // 1. Sign in -> authenticated session
        await transport.enqueue(.plist(["resultCode": 0, "sessionID": "sess-http-1", "ttlSeconds": 3600]))
        let account = AccountRef(id: "dev@example.com", displayLabel: "dev@example.com")
        guard case .authenticated(let session) = try await engine.signIn(account: account, consent: makeConsent(.signIn), at: Self.now) else {
            return XCTFail("Expected authenticated session")
        }

        // 2. Fetch teams + portal snapshot + certificates + provisioning profile
        await transport.enqueue(.plist([
            "resultCode": 0,
            "teams": [["teamId": "TEAMHTTP1", "name": "Test Team", "isFree": true]],
        ]))
        let teams = try await engine.teams(session: session, at: Self.now)
        XCTAssertEqual(teams, [TeamRecord(id: "TEAMHTTP1", name: "Test Team", isFreeAccount: true)])

        await transport.enqueue(.plist([
            "resultCode": 0,
            "isComplete": true,
            "availableQuantity": 8,
            "appIds": [["identifier": "TEAMHTTP1.com.example.one"]],
        ]))
        let snap = try await engine.portalSnapshot(session: session, team: "TEAMHTTP1", at: Self.now)
        XCTAssertEqual(snap.identifiers, ["TEAMHTTP1.com.example.one"])
        XCTAssertEqual(snap.remaining, 8)

        let expiryDate = Self.now.addingTimeInterval(86_400)
        await transport.enqueue(.plist([
            "resultCode": 0,
            "certificates": [["serialNumber": "ABC123", "expirationDate": expiryDate, "keyReference": "keychain:abc"]],
        ]))
        let certs = try await engine.certificates(session: session, team: "TEAMHTTP1", at: Self.now)
        XCTAssertEqual(certs.map(\.certificateSerial), ["ABC123"])

        await transport.enqueue(.plist([
            "resultCode": 0,
            "provisioningProfile": [
                "UUID": "PROF-UUID-1",
                "appId": "TEAMHTTP1.TEAMHTTP1.com.example.one",
                "expirationDate": expiryDate,
                "certificateSerials": ["ABC123"],
            ],
        ]))
        let profile = try await engine.profile(
            session: session,
            team: "TEAMHTTP1",
            installedIdentifier: "TEAMHTTP1.com.example.one",
            devices: [DeviceRecord.ID("dev-1")],
            consent: makeConsent(.provisionProfile),
            at: Self.now
        )
        XCTAssertEqual(profile.uuid, "PROF-UUID-1")

        // 3. Portal numeric resultCode 7460 -> .appIDQuota via AccountDiagnostics
        await transport.enqueue(.plist(["resultCode": 7460, "resultString": "raw apple string never echoed"]))
        do {
            _ = try await engine.portalSnapshot(session: session, team: "TEAMHTTP1", at: Self.now)
            XCTFail("Expected portalRejected")
        } catch let err as AccountError {
            guard case .portalRejected(let diag) = err else { return XCTFail("Wrong error: \(err)") }
            XCTAssertEqual(diag.category, .appIDQuota)
            XCTAssertEqual(diag.typedCode, "maximumappidlimitreached")
        }

        // 4. Uncertain timeout during App ID registration -> .ambiguousTransaction + .unknown in ledger
        await transport.enqueue(.plist([
            "resultCode": 0,
            "isComplete": true,
            "availableQuantity": 8,
            "appIds": [],
        ]))
        await transport.enqueue(.error(URLError(.timedOut)))

        let part = PlannedPart(
            path: "",
            originalIdentifier: "com.continuum.sentinel",
            installedIdentifier: "TEAMHTTP1.com.continuum.sentinel",
            profile: nil
        )
        do {
            _ = try await engine.ensureAppIDsRegistered(
                session: session,
                team: "TEAMHTTP1",
                plannedParts: [part],
                consent: makeConsent(.registerAppID),
                at: Self.now
            )
            XCTFail("Expected portalRejected")
        } catch let err as AccountError {
            guard case .portalRejected(let diag) = err else { return XCTFail("Wrong error: \(err)") }
            XCTAssertEqual(diag.category, .ambiguousTransaction)
            XCTAssertEqual(diag.retrySafety, .neverAutoRetry)
        }

        let open = try await ledger.openRequests()
        XCTAssertEqual(open.count, 1)
        XCTAssertEqual(open.first?.state, .unknown)

        // Verify XML plist Content-Type, GS token, and Anisette headers were attached.
        let requests = await transport.recordedRequests
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Content-Type"), "text/x-xml-plist")
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "X-Apple-I-MD"), "fixture-md")
        XCTAssertEqual(requests.dropFirst().first?.value(forHTTPHeaderField: "X-Apple-GS-Token"), "sess-http-1")
    }

    func testURLSessionPortalTransportSanitizesRedirectsAndRejectsUntrustedHosts() {
        var allowedReq = URLRequest(url: URL(string: "https://developerservices2.apple.com/services/QH65B2/listTeams.action")!)
        allowedReq.setValue("Bearer token-value", forHTTPHeaderField: "Authorization")
        allowedReq.setValue("session=xyz", forHTTPHeaderField: "Cookie")

        let sanitized = URLSessionPortalHTTPTransport.sanitizeRedirect(allowedReq)
        XCTAssertNotNil(sanitized)
        XCTAssertNil(sanitized?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(sanitized?.value(forHTTPHeaderField: "Cookie"))

        let httpReq = URLRequest(url: URL(string: "http://developerservices2.apple.com/services")!)
        XCTAssertNil(URLSessionPortalHTTPTransport.sanitizeRedirect(httpReq))

        let evilReq = URLRequest(url: URL(string: "https://evil.example.com/services")!)
        XCTAssertNil(URLSessionPortalHTTPTransport.sanitizeRedirect(evilReq))

        let credsReq = URLRequest(url: URL(string: "https://user:pass@developerservices2.apple.com/services")!)
        XCTAssertNil(URLSessionPortalHTTPTransport.sanitizeRedirect(credsReq))
    }
}
