// Continuum's sign-in to an Apple Account, for the developer services (App IDs, devices, profiles).
//
// The app drives it one step at a time, so the screen stays in charge: `begin` proves the password and either
// finishes or asks for a code; `submit` checks the code, proves the password again (Apple wants a second proof
// after a code) and fetches the developer-services token. Between the two steps only the stretched password is
// held, never the password itself, and all of it is forgotten on success, failure or `cancel`.
//
// Headers come from an `AnisetteHeaderProvider` (Continuum's private sign-in server). Requests go only to
// https://gsa.apple.com. Protocol knowledge from getting the old Setup to sign in on 2026-12-31.

import AccountEngine
import Foundation

public struct AppleDeveloperSession: Sendable, Equatable {
    public let accountID: String      // Apple's "adsid"
    public let token: String          // the developer-services token: a secret, for the keychain only
    public let expires: Date?
    public let name: String
}

public enum CodeDelivery: Sendable, Equatable {
    case appleDevices
    case text(to: String)
    case call(to: String)
}

public enum SignInStep: Sendable, Equatable {
    case needsCode(CodeDelivery, note: String?)
    case signedIn(AppleDeveloperSession)
}

public struct SignInIdentity: Sendable {
    public var userAgent = "akd/1.0 CFNetwork/808.1.4"
    public var appName = "Continuum"
    public var bundleID = "org.continuum.next"
    public init() {}
}

public actor AppleAccountSignIn {
    private static let lookup = URL(string: "https://gsa.apple.com/grandslam/GsService2/lookup")!
    private static let tokenApp = "com.apple.gs.xcode.auth"
    private static let codeTries = 5

    private let transport: any PortalHTTPTransport
    private let server: any AnisetteHeaderProvider
    private let identity: SignInIdentity
    private let clock: @Sendable () -> Date

    private struct Waiting {
        let account: String
        let stretched: StretchedPassword
        let sessionData: [String: Any]
        let urls: [String: URL]
        let delivery: CodeDelivery
        let phoneID: Int?
        var triesLeft: Int
    }
    private var waiting: Waiting?

    public init(transport: any PortalHTTPTransport, server: any AnisetteHeaderProvider, identity: SignInIdentity = SignInIdentity(),
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport; self.server = server; self.identity = identity; self.clock = clock
    }

    public func cancel() { waiting = nil }

    /// Proves the password. Ends signed in, or waiting for a code Apple has sent.
    public func begin(account: String, password: String) async throws -> SignInStep {
        waiting = nil
        let urls = try await serviceURLs()
        let proof = try await provePassword(account: account, urls: urls) { method, salt, iterations in
            try StretchedPassword(password, method: method, salt: salt, iterations: iterations)
        }
        switch proof.next {
        case .done:
            return .signedIn(try await developerToken(urls: urls, sessionData: proof.sessionData))
        case .code(let byPhone, let alreadySent):
            let (delivery, phoneID) = try await chooseDelivery(urls: urls, sessionData: proof.sessionData, byPhone: byPhone)
            if !alreadySent { try await sendCode(urls: urls, sessionData: proof.sessionData, delivery: delivery, phoneID: phoneID) }
            waiting = Waiting(account: account, stretched: proof.stretched, sessionData: proof.sessionData, urls: urls,
                              delivery: delivery, phoneID: phoneID, triesLeft: Self.codeTries)
            return .needsCode(delivery, note: nil)
        }
    }

    /// Checks the code, then finishes signing in. A wrong code asks again, a few times.
    public func submit(code: String) async throws -> SignInStep {
        guard var w = waiting else { throw SignInProblem.noSignInInProgress }
        let digits = code.trimmingCharacters(in: .whitespaces)
        guard digits.count == 6, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else {
            return .needsCode(w.delivery, note: "The code is 6 digits.")
        }
        do {
            guard try await checkCode(urls: w.urls, sessionData: w.sessionData, delivery: w.delivery, phoneID: w.phoneID, code: digits) else {
                w.triesLeft -= 1
                if w.triesLeft <= 0 { waiting = nil; throw SignInProblem.wrongCode }
                waiting = w
                return .needsCode(w.delivery, note: SignInProblem.wrongCode.words)
            }
            let stretched = w.stretched
            let proof = try await provePassword(account: w.account, urls: w.urls) { method, salt, iterations in
                guard stretched.fits(method: method, salt: salt, iterations: iterations) else {
                    throw SignInProblem.appleChanged("new password parameters after the code")
                }
                return stretched
            }
            guard case .done = proof.next else { throw SignInProblem.appleChanged("another request for a code after the code") }
            let session = try await developerToken(urls: w.urls, sessionData: proof.sessionData)
            waiting = nil
            return .signedIn(session)
        } catch {
            if waiting != nil, (error as? SignInProblem) != nil { waiting = nil }
            throw error
        }
    }

    // MARK: transport

    static func isApple(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == "gsa.apple.com" && url.user == nil && url.password == nil && url.port == nil
    }

    private func machine() async throws -> MachineIdentity {
        let headers: [String: String]
        do { headers = try await server.headers(at: clock()) } catch { throw SignInProblem.appleUnavailable }
        return try MachineIdentity(headers)
    }

    private func headers(_ m: MachineIdentity, json: Bool = false) -> [String: String] {
        let type = json ? "application/json" : "text/x-xml-plist"
        return ["Content-Type": type, "Accept": type, "X-Mme-Client-Info": m.clientInfo, "User-Agent": identity.userAgent,
                "X-Xcode-Version": "14.2 (14C18)", "X-Apple-App-Info": Self.tokenApp]
    }

    private func exchange(_ method: String, _ url: URL, _ headers: [String: String], _ body: Data? = nil) async throws -> (Data, Int) {
        guard Self.isApple(url) else { throw SignInProblem.notApple }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = method
        request.httpBody = body
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        let (data, response): (Data, HTTPURLResponse)
        do { (data, response) = try await transport.send(request) } catch { throw SignInProblem.appleUnavailable }
        if response.statusCode == 429 { throw SignInProblem.slowDown }
        if response.statusCode == 503 { throw SignInProblem.appleUnavailable }
        return (data, response.statusCode)
    }

    /// One request to the sign-in service: an envelope out, Apple's answer back, Apple's refusals as problems.
    private func ask(_ url: URL, _ request: [String: Any], _ m: MachineIdentity, extra: [String: String] = [:]) async throws -> [String: Any] {
        let (data, status) = try await exchange("POST", url, headers(m).merging(extra) { $1 }, try AppleWire.envelope(request))
        guard let answer = AppleWire.answer(data) else { throw SignInProblem.appleChanged("HTTP \(status) without a property list") }
        if let problem = AppleWire.problem(answer) { throw problem }
        guard (200..<300).contains(status) else { throw SignInProblem.appleChanged("HTTP \(status)") }
        return answer
    }

    private func serviceURLs() async throws -> [String: URL] {
        let (data, status) = try await exchange("GET", Self.lookup, headers(try await machine()))
        guard (200..<300).contains(status), let urls = AppleWire.dictionary(data)?["urls"] as? [String: Any] else { throw SignInProblem.appleUnavailable }
        var found = [String: URL]()
        for case let (name, text as String) in urls { if let url = URL(string: text), Self.isApple(url) { found[name] = url } }
        guard found["gsService"] != nil else { throw SignInProblem.appleChanged("no sign-in address") }
        return found
    }

    // MARK: password

    private enum Next { case done; case code(byPhone: Bool, alreadySent: Bool) }
    private struct Proof { let stretched: StretchedPassword; let sessionData: [String: Any]; let next: Next }

    private func provePassword(account: String, urls: [String: URL],
                               stretch: (String, [UInt8], Int) throws -> StretchedPassword) async throws -> Proof {
        let service = urls["gsService"]!
        let m = try await machine()
        let me = ["X-Apple-I-Client-Bundle-Id": identity.bundleID, "X-Apple-Client-App-Name": identity.appName]
        let srp = SRPClient()
        let first = try await ask(service, ["A2k": Data(srp.publicValue), "cpd": m.clientData, "o": "init", "ps": ["s2k", "s2k_fo"], "u": account], m, extra: me)
        guard let iterations = first["i"] as? Int, let round = first["c"] as? String else { throw SignInProblem.appleChanged("an incomplete first answer") }
        let salt = try AppleWire.data(first, "s")
        let stretched = try stretch(first["sp"] as? String ?? "s2k", salt, iterations)
        let session: SRPSession
        do { session = try srp.process(user: account, salt: salt, serverPublic: try AppleWire.data(first, "B"), password: stretched.value) }
        catch is SRPError { throw SignInProblem.notApple }
        let second = try await ask(service, ["M1": Data(session.clientProof), "c": round, "cpd": m.clientData, "o": "complete", "u": account], m, extra: me)
        do { try session.verify(serverProof: try AppleWire.data(second, "M2")) } catch { throw SignInProblem.notApple }
        guard let sessionData = AppleKeys.sessionData(try AppleWire.data(second, "spd"), srp: session) else { throw SignInProblem.notApple }
        let status = AppleWire.status(second)
        let next: Next
        switch status["au"] as? String {
        case "trustedDeviceSecondaryAuth": next = .code(byPhone: false, alreadySent: false)
        case "secondaryAuth": next = .code(byPhone: true, alreadySent: false)
        case "repair": next = .done                                  // no second factor set up
        default: next = status["hsc"] as? Int == 409 ? .code(byPhone: false, alreadySent: true) : .done
        }
        return Proof(stretched: stretched, sessionData: sessionData, next: next)
    }

    // MARK: code

    private func codeHeaders(_ sessionData: [String: Any], json: Bool) async throws -> [String: String] {
        let m = try await machine()
        var h = headers(m, json: json).merging(m.headers) { $1 }
        let pair = "\(sessionData["adsid"] as? String ?? ""):\(sessionData["GsIdmsToken"] as? String ?? "")"
        h["X-Apple-Identity-Token"] = Data(pair.utf8).base64EncodedString()
        h["X-Apple-I-MD-RINFO"] = m.routing
        return h
    }

    private static func json(_ data: Data) -> [String: Any] { ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:] }
    private static func errorCode(_ data: Data) -> String? { ((json(data)["serviceErrors"] as? [[String: Any]])?.first?["code"]) as? String }

    private func chooseDelivery(urls: [String: URL], sessionData: [String: Any], byPhone: Bool) async throws -> (CodeDelivery, Int?) {
        let (data, _) = try await exchange("GET", URL(string: "https://gsa.apple.com/auth")!, try await codeHeaders(sessionData, json: true))
        let reply = Self.json(data)
        let phones: [(id: Int, shown: String, voice: Bool)] = (reply["trustedPhoneNumbers"] as? [[String: Any]] ?? []).compactMap {
            guard let id = $0["id"] as? Int, id >= 0 else { return nil }
            return (id, $0["numberWithDialCode"] as? String ?? "your trusted number", $0["pushMode"] as? String == "voice")
        }
        if phones.isEmpty, reply["noTrustedDevices"] as? Bool == true { throw SignInProblem.noPlaceForCode }
        guard byPhone else { return (.appleDevices, nil) }
        let phone = phones.first(where: { !$0.voice }) ?? phones.first ?? (1, "your trusted number", false)
        return (phone.voice ? .call(to: phone.shown) : .text(to: phone.shown), phone.id)
    }

    private func sendCode(urls: [String: URL], sessionData: [String: Any], delivery: CodeDelivery, phoneID: Int?) async throws {
        if delivery == .appleDevices {
            guard let url = urls["trustedDeviceSecondaryAuth"] else { throw SignInProblem.appleChanged("no address for a device code") }
            _ = try await exchange("GET", url, try await codeHeaders(sessionData, json: false))
            return
        }
        let body = try JSONSerialization.data(withJSONObject: ["phoneNumber": ["id": phoneID ?? 1], "mode": Self.mode(delivery)])
        let (data, status) = try await exchange("PUT", URL(string: "https://gsa.apple.com/auth/verify/phone")!, try await codeHeaders(sessionData, json: true), body)
        // -22979 and -22981: a code was sent a moment ago and still holds.
        if !(200..<300).contains(status), !["-22979", "-22981"].contains(Self.errorCode(data) ?? "") {
            throw SignInProblem.appleChanged("no code sent (HTTP \(status))")
        }
    }

    private static func mode(_ delivery: CodeDelivery) -> String { if case .call = delivery { return "voice" } else { return "sms" } }

    private func checkCode(urls: [String: URL], sessionData: [String: Any], delivery: CodeDelivery, phoneID: Int?, code: String) async throws -> Bool {
        if delivery == .appleDevices {
            guard let url = urls["validateCode"] else { throw SignInProblem.appleChanged("no address to check a code") }
            var h = try await codeHeaders(sessionData, json: false)
            h["security-code"] = code
            let (data, status) = try await exchange("GET", url, h)
            guard let answer = AppleWire.dictionary(data) else { throw SignInProblem.appleChanged("HTTP \(status) for the code") }
            switch AppleWire.problem(answer) {
            case nil: return true
            case .wrongCode?: return false
            case let other?: throw other
            }
        }
        let body = try JSONSerialization.data(withJSONObject: ["securityCode": ["code": code], "phoneNumber": ["id": phoneID ?? 1], "mode": Self.mode(delivery)])
        let (data, status) = try await exchange("POST", URL(string: "https://gsa.apple.com/auth/verify/phone/securitycode")!,
                                                try await codeHeaders(sessionData, json: true), body)
        if (200..<300).contains(status) { return true }
        if let error = Self.errorCode(data), error != "-21669" { throw SignInProblem.appleChanged("a refused code (\(error))") }
        if status >= 500 { throw SignInProblem.appleUnavailable }
        return false
    }

    // MARK: token

    private func developerToken(urls: [String: URL], sessionData: [String: Any]) async throws -> AppleDeveloperSession {
        guard let accountID = sessionData["adsid"] as? String, !accountID.isEmpty, let idms = sessionData["GsIdmsToken"] as? String,
              let sk = sessionData["sk"] as? Data, let round = sessionData["c"] as? Data else { throw SignInProblem.appleChanged("incomplete session data") }
        let m = try await machine()
        let checksum = AppleKeys.mac(Array(sk), Array("apptokens".utf8), Array(accountID.utf8), Array(Self.tokenApp.utf8))
        let answer = try await ask(urls["gsService"]!, ["app": [Self.tokenApp], "c": round, "checksum": Data(checksum), "cpd": m.clientData,
                                                        "o": "apptokens", "u": accountID, "t": idms], m)
        guard let opened = AppleKeys.openToken(try AppleWire.data(answer, "et"), sessionKey: Array(sk)),
              let token = AppleWire.dictionary(Data(opened)) else { throw SignInProblem.notApple }
        guard token["status-code"] as? Int == 200, let entry = (token["t"] as? [String: Any])?[Self.tokenApp] as? [String: Any],
              let value = entry["token"] as? String, !value.isEmpty else { throw SignInProblem.appleChanged("no developer-services token") }
        let name = [sessionData["fn"] as? String, sessionData["ln"] as? String].compactMap { $0 }.joined(separator: " ")
        return AppleDeveloperSession(accountID: accountID, token: value,
                                     expires: (entry["expiry"] as? Int).map { Date(timeIntervalSince1970: Double($0) / 1000) }, name: name)
    }
}
