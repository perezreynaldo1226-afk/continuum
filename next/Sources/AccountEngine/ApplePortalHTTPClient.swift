// Continuum Next — AccountEngine: Offline-testable Apple Developer Portal HTTP adapter.
//
// SECURITY & SAFETY:
// - Talks only through an injectable `PortalHTTPTransport` protocol (defaults to no live
//   Apple network calls unless an authorized transport is injected by the host).
// - Enforces HTTPS-only + explicit host allowlist (rejects `http://`, embedded credentials,
//   and untrusted hosts).
// - Never echoes raw server error messages; maps known portal codes via `AccountDiagnostics`.
// - Never persists passwords, session tokens, or private keys.

import ContinuumCore
import Foundation

public protocol PortalHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public protocol AnisetteHeaderProvider: Sendable {
    func headers(at now: Date) async throws -> [String: String]
}

/// Offline/fixture Anisette header provider for tests and simulator dry-runs.
public struct FixtureAnisetteProvider: AnisetteHeaderProvider {
    private let fixedHeaders: [String: String]

    public init(fixedHeaders: [String: String] = [
        "X-Apple-I-MD": "fixture-md",
        "X-Apple-I-MD-M": "fixture-md-m",
        "X-Apple-I-MD-RINFO": "17106176",
    ]) {
        self.fixedHeaders = fixedHeaders
    }

    public func headers(at now: Date) async throws -> [String: String] {
        var merged = fixedHeaders
        merged["X-Apple-I-Client-Time"] = ISO8601DateFormatter().string(from: now)
        return merged
    }
}

public struct PortalEndpointConfiguration: Equatable, Sendable {
    public let baseURL: URL
    public let allowedHosts: Set<String>

    public init(
        baseURL: URL = URL(string: "https://developerservices2.apple.com/services/QH65B2")!,
        allowedHosts: Set<String> = ["developerservices2.apple.com", "gsa.apple.com", "appstoreconnect.apple.com"]
    ) {
        self.baseURL = baseURL
        self.allowedHosts = Set(allowedHosts.map { $0.lowercased() })
    }

    public func validatedURL(path: String) throws -> URL {
        guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host?.lowercased(),
              allowedHosts.contains(host) else {
            throw AccountError.portalUnusable
        }
        return url
    }
}

/// `AccountPortalClient` implementation using injectable `PortalHTTPTransport` and
/// `AnisetteHeaderProvider`. Interactive Grandslam/SRP sign-in must be supplied by an
/// authorized host transport; this adapter handles authenticated portal JSON/REST calls
/// and fails closed on untrusted URLs or ambiguous network timeouts.
public actor ApplePortalHTTPClient: AccountPortalClient {
    private let transport: any PortalHTTPTransport
    private let anisette: any AnisetteHeaderProvider
    private let endpoints: PortalEndpointConfiguration

    public init(
        transport: any PortalHTTPTransport,
        anisette: any AnisetteHeaderProvider = FixtureAnisetteProvider(),
        endpoints: PortalEndpointConfiguration = PortalEndpointConfiguration()
    ) {
        self.transport = transport
        self.anisette = anisette
        self.endpoints = endpoints
    }

    public func signIn(account: AccountRef, consent: AccountMutationConsent, at now: Date = Date()) async throws -> AccountSignInResult {
        guard consent.ownerConfirmed, consent.action == .signIn else {
            throw AccountError.consentRequired(.signIn)
        }
        let url = try endpoints.validatedURL(path: "auth/signin")
        let payload = try JSONSerialization.data(withJSONObject: ["account": account.id])
        let data = try await postJSON(url: url, body: payload, session: nil, transactionState: .notDispatched)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AccountError.portalUnusable
        }
        if let challenge = obj["challengeID"] as? String, !challenge.isEmpty {
            return .twoFactorRequired(challengeID: challenge)
        }
        guard let sessionID = obj["sessionID"] as? String, !sessionID.isEmpty else {
            throw AccountError.portalUnusable
        }
        let ttl = (obj["ttlSeconds"] as? TimeInterval) ?? 3600
        return .authenticated(AccountSessionRef(
            account: account,
            sessionID: sessionID,
            issuedAt: now,
            expiresAt: now.addingTimeInterval(max(ttl, 60))
        ))
    }

    public func submitTwoFactor(challengeID: String, code: String, at now: Date = Date()) async throws -> AccountSessionRef {
        let url = try endpoints.validatedURL(path: "auth/2fa")
        let payload = try JSONSerialization.data(withJSONObject: ["challengeID": challengeID, "code": code])
        let data = try await postJSON(url: url, body: payload, session: nil, transactionState: .notDispatched)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accountID = obj["accountID"] as? String,
              let displayLabel = obj["displayLabel"] as? String,
              let sessionID = obj["sessionID"] as? String else {
            throw AccountError.portalUnusable
        }
        let ttl = (obj["ttlSeconds"] as? TimeInterval) ?? 3600
        return AccountSessionRef(
            account: AccountRef(id: accountID, displayLabel: displayLabel),
            sessionID: sessionID,
            issuedAt: now,
            expiresAt: now.addingTimeInterval(max(ttl, 60))
        )
    }

    public func fetchTeams(session: AccountSessionRef) async throws -> [TeamRecord] {
        let url = try endpoints.validatedURL(path: "listTeams.action")
        let data = try await postJSON(url: url, body: Data("{}".utf8), session: session, transactionState: .notDispatched)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawTeams = obj["teams"] as? [[String: Any]] else {
            throw AccountError.portalUnusable
        }
        return rawTeams.compactMap { item in
            guard let id = item["teamId"] as? String, !id.isEmpty,
                  let name = item["name"] as? String else { return nil }
            let type = (item["type"] as? String)?.lowercased() ?? ""
            let isFree = (item["isFree"] as? Bool) ?? (type == "individual" || type == "free")
            return TeamRecord(id: id, name: name, isFreeAccount: isFree)
        }
    }

    public func fetchPortalSnapshot(session: AccountSessionRef, team: String, at now: Date) async throws -> PortalSnapshot {
        let url = try endpoints.validatedURL(path: "ios/listAppIds.action")
        let body = try JSONSerialization.data(withJSONObject: ["teamId": team])
        let data = try await postJSON(url: url, body: body, session: session, transactionState: .notDispatched)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawIDs = obj["appIds"] as? [[String: Any]] else {
            throw AccountError.portalUnusable
        }
        let identifiers = rawIDs.compactMap { $0["identifier"] as? String }
        let isComplete = (obj["isComplete"] as? Bool) ?? true
        let remaining = obj["availableQuantity"] as? Int
        return PortalSnapshot(
            team: team,
            takenAt: now,
            isComplete: isComplete,
            identifiers: identifiers,
            remaining: remaining
        )
    }

    public func listCertificates(session: AccountSessionRef, team: String) async throws -> [SigningIdentityRef] {
        let url = try endpoints.validatedURL(path: "ios/listAllDevelopmentCerts.action")
        let body = try JSONSerialization.data(withJSONObject: ["teamId": team])
        let data = try await postJSON(url: url, body: body, session: session, transactionState: .notDispatched)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawCerts = obj["certificates"] as? [[String: Any]] else {
            throw AccountError.portalUnusable
        }
        let formatter = ISO8601DateFormatter()
        return rawCerts.compactMap { item in
            guard let serial = item["serialNumber"] as? String,
                  let expiryStr = item["expirationDate"] as? String,
                  let expiresAt = formatter.date(from: expiryStr) else { return nil }
            let keyRef = (item["keyReference"] as? String) ?? "keychain:\(serial)"
            return SigningIdentityRef(team: team, certificateSerial: serial, expiresAt: expiresAt, keyReference: keyRef)
        }
    }

    public func requestCertificate(
        session: AccountSessionRef,
        team: String,
        keyReference: String,
        consent: AccountMutationConsent
    ) async throws -> SigningIdentityRef {
        guard consent.ownerConfirmed, consent.action == .createCertificate else {
            throw AccountError.consentRequired(.createCertificate)
        }
        let url = try endpoints.validatedURL(path: "ios/submitDevelopmentCSR.action")
        let body = try JSONSerialization.data(withJSONObject: ["teamId": team, "keyReference": keyReference])
        let data = try await postJSON(url: url, body: body, session: session, transactionState: .dispatchedOrUncertain)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let serial = obj["serialNumber"] as? String,
              let expiryStr = obj["expirationDate"] as? String,
              let expiresAt = ISO8601DateFormatter().date(from: expiryStr) else {
            throw AccountError.portalUnusable
        }
        return SigningIdentityRef(team: team, certificateSerial: serial, expiresAt: expiresAt, keyReference: keyReference)
    }

    public func revokeCertificate(
        session: AccountSessionRef,
        team: String,
        serial: String,
        consent: AccountMutationConsent
    ) async throws {
        guard consent.ownerConfirmed, consent.action == .revokeCertificate else {
            throw AccountError.consentRequired(.revokeCertificate)
        }
        let url = try endpoints.validatedURL(path: "ios/revokeDevelopmentCert.action")
        let body = try JSONSerialization.data(withJSONObject: ["teamId": team, "serialNumber": serial])
        _ = try await postJSON(url: url, body: body, session: session, transactionState: .dispatchedOrUncertain)
    }

    public func registerAppID(
        session: AccountSessionRef,
        team: String,
        identifier: String,
        name: String,
        consent: AccountMutationConsent
    ) async throws {
        guard consent.ownerConfirmed, consent.action == .registerAppID else {
            throw AccountError.consentRequired(.registerAppID)
        }
        let url: URL
        do {
            url = try endpoints.validatedURL(path: "ios/addAppId.action")
        } catch {
            throw AppIDRequestNotSent()
        }
        let body = try JSONSerialization.data(withJSONObject: ["teamId": team, "identifier": identifier, "name": name])
        _ = try await postJSON(url: url, body: body, session: session, transactionState: .dispatchedOrUncertain)
    }

    public func fetchProfile(
        session: AccountSessionRef,
        team: String,
        installedIdentifier: String,
        devices: [DeviceRecord.ID],
        consent: AccountMutationConsent
    ) async throws -> ProfileMetadata {
        guard consent.ownerConfirmed, consent.action == .provisionProfile else {
            throw AccountError.consentRequired(.provisionProfile)
        }
        let url = try endpoints.validatedURL(path: "ios/downloadTeamProvisioningProfile.action")
        let body = try JSONSerialization.data(withJSONObject: [
            "teamId": team,
            "bundleId": installedIdentifier,
            "devices": devices.map(\.value),
        ])
        let data = try await postJSON(url: url, body: body, session: session, transactionState: .notDispatched)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let uuid = obj["uuid"] as? String,
              let appID = obj["applicationIdentifier"] as? String,
              let expiryStr = obj["expirationDate"] as? String,
              let expiresAt = ISO8601DateFormatter().date(from: expiryStr) else {
            throw AccountError.portalUnusable
        }
        let serials = (obj["certificateSerials"] as? [String]) ?? []
        let deviceCount = (obj["deviceCount"] as? Int) ?? devices.count
        let entitlements = (obj["entitlementKeys"] as? [String]) ?? []
        return ProfileMetadata(
            uuid: uuid,
            team: team,
            applicationIdentifier: appID,
            expiresAt: expiresAt,
            certificateSerials: serials,
            deviceCount: deviceCount,
            entitlementKeys: entitlements
        )
    }

    // MARK: - Request Execution & Safe Error Mapping

    private func postJSON(
        url: URL,
        body: Data,
        session: AccountSessionRef?,
        transactionState: TransactionDispatchState
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let session {
            request.setValue(session.sessionID, forHTTPHeaderField: "X-Continuum-Session-Ref")
        }
        let anisetteHeaders = try await anisette.headers(at: Date())
        for (key, value) in anisetteHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport.send(request)
        } catch let urlError as URLError where transactionState == .notDispatched && Self.isPreDispatchFailure(urlError) {
            let diag = AccountDiagnostics.classify(
                AccountErrorInput(source: "portal", code: "timedout", transactionState: .notDispatched)
            )
            throw AccountError.portalRejected(diag)
        } catch {
            let diag = AccountDiagnostics.classify(
                AccountErrorInput(source: "portal", code: "timedout", transactionState: transactionState)
            )
            throw AccountError.portalRejected(diag)
        }

        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let portalCode = obj["errorCode"] as? String, !portalCode.isEmpty {
            let diag = AccountDiagnostics.classify(
                AccountErrorInput(source: "portal", code: portalCode, transactionState: transactionState)
            )
            throw AccountError.portalRejected(diag)
        }

        guard (200..<300).contains(response.statusCode) else {
            let diag = AccountDiagnostics.classify(
                AccountErrorInput(source: "portal", code: nil, transactionState: transactionState)
            )
            throw AccountError.portalRejected(diag)
        }

        return data
    }

    private static func isPreDispatchFailure(_ error: URLError) -> Bool {
        switch error.code {
        case .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }
}

/// Ephemeral, cookie-free, HTTPS-only `URLSession` transport for Apple Developer Portal requests.
/// Does not perform any network calls unless explicitly invoked by a host-authorized session.
public final class URLSessionPortalHTTPTransport: NSObject, PortalHTTPTransport, URLSessionTaskDelegate, @unchecked Sendable {
    private let session: URLSession
    private let allowedHosts: Set<String>

    public init(
        allowedHosts: Set<String> = PortalEndpointConfiguration().allowedHosts,
        timeout: TimeInterval = 30
    ) {
        self.allowedHosts = Set(allowedHosts.map { $0.lowercased() })
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout * 2, 60)
        self.session = URLSession(configuration: config)
        super.init()
    }

    deinit {
        session.invalidateAndCancel()
    }

    public static func sanitizeRedirect(
        _ request: URLRequest,
        allowedHosts: Set<String> = PortalEndpointConfiguration().allowedHosts
    ) -> URLRequest? {
        guard let url = request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host?.lowercased(),
              allowedHosts.contains(host) else {
            return nil
        }
        var sanitized = request
        sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
        return sanitized
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(Self.sanitizeRedirect(request, allowedHosts: allowedHosts))
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard Self.sanitizeRedirect(request, allowedHosts: allowedHosts) != nil else {
            throw AccountError.portalUnusable
        }
        let (data, response) = try await session.data(for: request, delegate: self)
        guard let http = response as? HTTPURLResponse else {
            throw AccountError.portalUnusable
        }
        if let finalURL = http.url {
            var check = URLRequest(url: finalURL)
            check.httpMethod = request.httpMethod
            guard Self.sanitizeRedirect(check, allowedHosts: allowedHosts) != nil else {
                throw AccountError.portalUnusable
            }
        }
        return (data, http)
    }
}
