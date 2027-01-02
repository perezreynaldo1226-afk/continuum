// Continuum Next — AccountEngine: Offline-testable Apple Developer Portal HTTP adapter.
//
// SECURITY & SAFETY:
// - Talks only through an injectable `PortalHTTPTransport` protocol (defaults to no live
//   Apple network calls unless an authorized transport is injected by the host).
// - Enforces HTTPS-only + explicit host allowlist (rejects `http://`, embedded credentials,
//   and untrusted hosts).
// - Speaks Apple Developer Portal XML property-list (`text/x-xml-plist`) wire format
//   for `QH65B2` portal endpoints (`listTeams`, `listAppIds`, certificates, profiles).
// - Never echoes raw server error messages; maps known numeric/typed portal codes via
//   `AccountDiagnostics`. Never persists passwords, session tokens, or private keys.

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
        "X-MMe-Client-Info": "<MacBookPro18,1> <macOS;15.0;24A335> <com.apple.AuthKit/1>",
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
    public let protocolVersion: String

    public init(
        baseURL: URL = URL(string: "https://developerservices2.apple.com/services/QH65B2")!,
        allowedHosts: Set<String> = ["developerservices2.apple.com", "gsa.apple.com", "appstoreconnect.apple.com"],
        protocolVersion: String = "QH65B2"
    ) {
        self.baseURL = baseURL
        self.allowedHosts = Set(allowedHosts.map { $0.lowercased() })
        self.protocolVersion = protocolVersion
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
/// `AnisetteHeaderProvider`. Uses Apple's XML property-list (`QH65B2`) wire format
/// for Developer Portal endpoints and fails closed on untrusted URLs or ambiguous timeouts.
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
        let obj = try await postPlist(url: url, fields: ["account": account.id], session: nil, transactionState: .notDispatched)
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
        let obj = try await postPlist(
            url: url,
            fields: ["challengeID": challengeID, "code": code],
            session: nil,
            transactionState: .notDispatched
        )
        guard let accountID = obj["accountID"] as? String,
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
        let obj = try await postPlist(url: url, fields: [:], session: session, transactionState: .notDispatched)
        guard let rawTeams = obj["teams"] as? [[String: Any]] else {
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
        let obj = try await postPlist(
            url: url,
            fields: ["teamId": team],
            session: session,
            transactionState: .notDispatched
        )
        guard let rawIDs = obj["appIds"] as? [[String: Any]] else {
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
        let obj = try await postPlist(
            url: url,
            fields: ["teamId": team],
            session: session,
            transactionState: .notDispatched
        )
        guard let rawCerts = obj["certificates"] as? [[String: Any]] else {
            throw AccountError.portalUnusable
        }
        return rawCerts.compactMap { item in
            guard let serial = item["serialNumber"] as? String,
                  let expiresAt = Self.parseDate(item["expirationDate"]) else { return nil }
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
        let obj = try await postPlist(
            url: url,
            fields: ["teamId": team, "keyReference": keyReference],
            session: session,
            transactionState: .dispatchedOrUncertain
        )
        let certDict = (obj["certRequest"] as? [String: Any]) ?? obj
        guard let serial = certDict["serialNumber"] as? String,
              let expiresAt = Self.parseDate(certDict["expirationDate"]) else {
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
        _ = try await postPlist(
            url: url,
            fields: ["teamId": team, "serialNumber": serial],
            session: session,
            transactionState: .dispatchedOrUncertain
        )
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
        _ = try await postPlist(
            url: url,
            fields: ["teamId": team, "identifier": identifier, "name": name],
            session: session,
            transactionState: .dispatchedOrUncertain
        )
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
        let obj = try await postPlist(
            url: url,
            fields: [
                "teamId": team,
                "bundleId": installedIdentifier,
                "deviceIds": devices.map(\.value),
            ],
            session: session,
            transactionState: .notDispatched
        )
        let profileDict = (obj["provisioningProfile"] as? [String: Any]) ?? obj
        guard let uuid = (profileDict["UUID"] as? String) ?? (profileDict["uuid"] as? String),
              let appID = (profileDict["appId"] as? String) ?? (profileDict["applicationIdentifier"] as? String),
              let expiresAt = Self.parseDate(profileDict["expirationDate"]) else {
            throw AccountError.portalUnusable
        }
        let serials = (profileDict["certificateSerials"] as? [String]) ?? []
        let deviceCount = (profileDict["deviceCount"] as? Int) ?? devices.count
        let entitlements = (profileDict["entitlementKeys"] as? [String]) ?? []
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

    // MARK: - XML Property-List Wire Format & Safe Error Mapping

    private func postPlist(
        url: URL,
        fields: [String: Any],
        session: AccountSessionRef?,
        transactionState: TransactionDispatchState
    ) async throws -> [String: Any] {
        var envelope: [String: Any] = [
            "protocolVersion": endpoints.protocolVersion,
            "requestId": UUID().uuidString,
            "userLocale": ["en_US"],
        ]
        for (key, value) in fields {
            envelope[key] = value
        }
        let body = try PropertyListSerialization.data(fromPropertyList: envelope, format: .xml, options: 0)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Accept")
        request.setValue("com.apple.gs.xcode.auth", forHTTPHeaderField: "X-Apple-App-Info")
        if let session {
            request.setValue(session.sessionID, forHTTPHeaderField: "X-Apple-GS-Token")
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

        guard let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            let diag = AccountDiagnostics.classify(
                AccountErrorInput(source: "portal", code: nil, transactionState: transactionState)
            )
            throw AccountError.portalRejected(diag)
        }

        if let resultCode = obj["resultCode"] as? Int, resultCode != 0 {
            let mapped = Self.mapPortalResultCode(resultCode)
            let diag = AccountDiagnostics.classify(
                AccountErrorInput(source: "portal", code: mapped, transactionState: transactionState)
            )
            throw AccountError.portalRejected(diag)
        }

        if let portalCode = obj["errorCode"] as? String, !portalCode.isEmpty {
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

        return obj
    }

    private static func mapPortalResultCode(_ code: Int) -> String? {
        switch code {
        case -20101, -20209:
            return "incorrectcredentials"
        case -22406, -22421, -80046:
            return "invalidanisettedata"
        case 35, 7460:
            return "maximumappidlimitreached"
        case 9401, 9412:
            return "bundleidentifierunavailable"
        case 7252, 7465:
            return "toomanycertificates"
        case 8200, 8201:
            return "missingprovisioningprofile"
        default:
            return nil
        }
    }

    private static func parseDate(_ raw: Any?) -> Date? {
        if let date = raw as? Date { return date }
        if let str = raw as? String { return ISO8601DateFormatter().date(from: str) }
        return nil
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
