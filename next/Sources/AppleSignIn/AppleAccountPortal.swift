// The account engine's real Apple client: `AccountPortalClient` on top of Continuum's own sign-in and
// developer-services client. Sessions are kept in memory behind random handles; the engine only ever sees the
// handle (`AccountSessionRef.sessionID`), never a token. Certificates are never made or revoked here.

import AccountEngine
import ContinuumCore
import Foundation

public actor AppleAccountPortal: AccountPortalClient {
    private let transport: any PortalHTTPTransport
    private let server: any AnisetteHeaderProvider
    private let sessionStore: (any AppleSessionStore)?
    private let password: @Sendable (AccountRef) async -> String?
    private var signIns = [String: (AccountRef, AppleAccountSignIn)]()
    private var sessions = [String: AppleDeveloperSession]()
    private var sessionAccounts = [String: AccountRef]()
    private var files = [String: Data]()

    /// `password` asks the owner for the password at the moment of signing in (nil: they cancelled). It isn't kept.
    public init(
        transport: any PortalHTTPTransport,
        server: any AnisetteHeaderProvider,
        sessionStore: (any AppleSessionStore)? = nil,
        password: @escaping @Sendable (AccountRef) async -> String?
    ) {
        self.transport = transport
        self.server = server
        self.sessionStore = sessionStore
        self.password = password
    }

    private func handle(_ session: AppleDeveloperSession, account: AccountRef, at now: Date) -> AccountSessionRef {
        let id = UUID().uuidString
        sessions[id] = session
        sessionAccounts[id] = account
        let expires = session.expires.map { min($0, now.addingTimeInterval(24 * 3600)) } ?? now.addingTimeInterval(3600)
        return AccountSessionRef(account: account, sessionID: id, issuedAt: now, expiresAt: expires)
    }

    private func persistAndHandle(_ session: AppleDeveloperSession, account: AccountRef, at now: Date) async -> AccountSessionRef {
        if let sessionStore {
            try? await sessionStore.save(StoredAppleSession(account: account, session: session))
        }
        return handle(session, account: account, at: now)
    }

    /// Restores a previously persisted session from `sessionStore` if it is still valid at `now`.
    public func restoreSession(account: AccountRef, at now: Date = Date()) async throws -> AccountSessionRef? {
        guard let sessionStore,
              let stored = try await sessionStore.load(accountEmail: account.id) else {
            return nil
        }
        if let expires = stored.expires, expires <= now {
            try? await sessionStore.delete(accountEmail: account.id)
            return nil
        }
        return handle(stored.developerSession, account: account, at: now)
    }

    public func signIn(account: AccountRef, consent: AccountMutationConsent, at now: Date) async throws -> AccountSignInResult {
        guard consent.ownerConfirmed, consent.action == .signIn else { throw AccountError.consentRequired(.signIn) }
        guard let typed = await password(account) else {
            throw AccountError.portalRejected(AccountDiagnostics.classify(
                AccountErrorInput(source: "portal", code: "usercancelled", transactionState: .notDispatched)
            ))
        }
        let signIn = AppleAccountSignIn(transport: transport, server: server)
        do {
            switch try await signIn.begin(account: account.id, password: typed) {
            case .signedIn(let session):
                return .authenticated(await persistAndHandle(session, account: account, at: now))
            case .needsCode:
                let challenge = UUID().uuidString
                signIns[challenge] = (account, signIn)
                return .twoFactorRequired(challengeID: challenge)
            }
        } catch SignInProblem.wrongPassword {
            throw AccountError.portalRejected(AccountDiagnostics.classify(
                AccountErrorInput(source: "portal", code: "incorrectcredentials", transactionState: .notDispatched)
            ))
        }
    }

    public func submitTwoFactor(challengeID: String, code: String, at now: Date) async throws -> AccountSessionRef {
        guard let (account, signIn) = signIns[challengeID] else { throw AccountError.wrongStep }
        do {
            switch try await signIn.submit(code: code) {
            case .signedIn(let session):
                signIns[challengeID] = nil
                return await persistAndHandle(session, account: account, at: now)
            case .needsCode:
                throw AccountError.twoFactorRequired          // a wrong or malformed code: ask again with the same challenge
            }
        } catch let problem as SignInProblem {
            signIns[challengeID] = nil
            throw problem
        }
    }

    public func signOut(_ session: AccountSessionRef) async {
        sessions[session.sessionID] = nil
        if let account = sessionAccounts.removeValue(forKey: session.sessionID), let sessionStore {
            try? await sessionStore.delete(accountEmail: account.id)
        }
    }

    private func services(_ ref: AccountSessionRef) throws -> AppleDeveloperServices {
        guard let session = sessions[ref.sessionID], ref.isValid(at: Date()) else { throw AccountError.sessionExpired }
        return AppleDeveloperServices(session: session, transport: transport, server: server)
    }

    public func fetchTeams(session: AccountSessionRef) async throws -> [TeamRecord] {
        try await services(session).teams().map { TeamRecord(id: $0.id, name: $0.name, isFreeAccount: $0.isFree) }
    }

    public func fetchPortalSnapshot(session: AccountSessionRef, team: String, at now: Date) async throws -> PortalSnapshot {
        let s = try services(session)
        let free = try await s.teams().first { $0.id == team }?.isFree ?? true
        let ids = try await s.appIDs(team: team).map(\.identifier)
        // A free team holds at most 10 App IDs at once (each lasts 7 days).
        return PortalSnapshot(team: team, takenAt: now, isComplete: true, identifiers: ids, remaining: free ? max(0, 10 - ids.count) : nil)
    }

    /// Read-only bootstrap eligibility, scoped to the current opaque session.
    public func bootstrapSnapshot(session: AccountSessionRef, team: String, certificateDER: Data,
                                  deviceUDID: String) async throws -> PortalSnapshot {
        guard sessionAccounts[session.sessionID] == session.account else { throw AccountError.sessionExpired }
        return try await services(session).bootstrapSnapshot(team: team, certificateDER: certificateDER, deviceUDID: deviceUDID)
    }

    public func listCertificates(session: AccountSessionRef, team: String) async throws -> [SigningIdentityRef] {
        try await services(session).certificates(team: team).map { c in
            let expires = SecCertificateCreateWithData(nil, c.content as CFData).flatMap(Self.notAfter) ?? .distantPast
            return SigningIdentityRef(team: team, certificateSerial: c.serial, expiresAt: expires, keyReference: "")
        }
    }

    static func notAfter(_ certificate: SecCertificate) -> Date? {
        #if os(macOS)
        guard let values = SecCertificateCopyValues(certificate, [kSecOIDX509V1ValidityNotAfter] as CFArray, nil) as? [CFString: Any],
              let entry = values[kSecOIDX509V1ValidityNotAfter] as? [CFString: Any], let seconds = entry[kSecPropertyKeyValue] as? Double
        else { return nil }
        return Date(timeIntervalSinceReferenceDate: seconds)
        #else
        return nil
        #endif
    }

    public func requestCertificate(session: AccountSessionRef, team: String, keyReference: String, consent: AccountMutationConsent) async throws -> SigningIdentityRef {
        throw AccountError.portalRejected(AccountDiagnostics.classify(AccountErrorInput(source: "continuum", code: "certificate-not-made-here", transactionState: .notDispatched)))
    }

    public func revokeCertificate(session: AccountSessionRef, team: String, serial: String, consent: AccountMutationConsent) async throws {
        throw AccountError.portalRejected(AccountDiagnostics.classify(AccountErrorInput(source: "continuum", code: "never-revoked", transactionState: .notDispatched)))
    }

    public func registerAppID(session: AccountSessionRef, team: String, identifier: String, name: String, consent: AccountMutationConsent) async throws {
        _ = try await services(session).addAppID(team: team, identifier: identifier, name: name, consent: consent)
    }

    /// `devices` must be exactly one device, whose ID is its UDID. The App ID must exist already (see `registerAppID`).
    public func fetchProfile(session: AccountSessionRef, team: String, installedIdentifier: String, devices: [DeviceRecord.ID],
                             consent: AccountMutationConsent) async throws -> ProfileMetadata {
        guard consent.ownerConfirmed, consent.action == .provisionProfile else { throw AccountError.consentRequired(.provisionProfile) }
        guard devices.count == 1, let udid = devices.first?.value else { throw AccountError.wrongStep }
        let fetched = try await services(session).profile(team: team, identifier: installedIdentifier, deviceUDID: udid, consent: nil)
        files[fetched.metadata.uuid] = fetched.file
        return fetched.metadata
    }

    /// The profile file behind metadata this portal returned, for the signing engine.
    public func profileFile(uuid: String) -> Data? { files[uuid] }
}
