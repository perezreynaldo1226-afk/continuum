// Continuum's client for Apple's developer services (developerservices2.apple.com, protocol QH65B2), used with
// an `AppleDeveloperSession` from `AppleAccountSignIn`. It reads teams, devices, App IDs and certificates, makes
// an App ID when the caller has the owner's consent, and downloads an App ID's development profile.
//
// What it never does: create or revoke a certificate, register or remove a device, or send a change twice.
// Reads and changes alike are sent once; a change whose answer was lost is reported as unknown, to be looked up
// before anything is asked again.

import AccountEngine
import ContinuumCore
import Foundation
import Security

public struct AppleTeam: Sendable, Equatable { public let id, name: String; public let isFree: Bool }
public struct AppleDevice: Sendable, Equatable { public let id, udid, name: String }
public struct AppleAppID: Sendable, Equatable { public let id, identifier, name: String }
public struct AppleCertificate: Sendable, Equatable { public let serial, name, machineName: String; public let content: Data }

public enum DeveloperServicesProblem: Error, Equatable, Sendable {
    case sessionEnded
    case refused(code: Int, words: String)
    case unreachable
    case unknownOutcome(String)
    case appleChanged(String)
    case deviceNotRegistered
    case appIDMissing(String)
    case profileMismatch(String)

    public var words: String {
        switch self {
        case .sessionEnded: return "The Apple sign-in has ended. Sign in again."
        case .refused(let code, let words): return "Apple refused: \(words) (\(code))."
        case .unreachable: return "Apple's developer services couldn't be reached. Nothing was changed."
        case .unknownOutcome(let what): return "It isn't known whether Apple did \(what). Continuum checks before asking again."
        case .appleChanged(let what): return "Apple answered with \(what). Nothing was changed."
        case .deviceNotRegistered: return "This iPhone isn't registered with the Apple Account yet."
        case .appIDMissing(let id): return "There's no App ID for \(id) yet."
        case .profileMismatch(let what): return "Apple's profile doesn't match (\(what)), so it wasn't used."
        }
    }
}

public actor AppleDeveloperServices {
    static let base = "https://developerservices2.apple.com/services/QH65B2/"
    static let client = "XABBG36SBA"

    private let session: AppleDeveloperSession
    private let transport: any PortalHTTPTransport
    private let server: any AnisetteHeaderProvider
    private let identity: SignInIdentity
    private let clock: @Sendable () -> Date

    public init(session: AppleDeveloperSession, transport: any PortalHTTPTransport, server: any AnisetteHeaderProvider,
                identity: SignInIdentity = SignInIdentity(), clock: @escaping @Sendable () -> Date = { Date() }) {
        self.session = session; self.transport = transport; self.server = server; self.identity = identity; self.clock = clock
    }

    private enum Kind { case read, change(String) }

    /// One call: an XML property list out with the fixed fields, Apple's property list back.
    private func call(_ endpoint: String, team: String? = nil, _ fields: [String: Any] = [:], kind: Kind = .read) async throws -> [String: Any] {
        let path = endpoint == "listTeams" ? endpoint : "ios/" + endpoint
        guard let url = URL(string: Self.base + path + ".action?clientId=" + Self.client) else { throw DeveloperServicesProblem.unreachable }
        var body = fields
        body["clientId"] = Self.client
        body["protocolVersion"] = "QH65B2"
        body["requestId"] = UUID().uuidString.uppercased()
        body["userLocale"] = ["en_US"]
        if let team { body["teamId"] = team }
        let machine: MachineIdentity
        do { machine = try MachineIdentity(try await server.headers(at: clock())) } catch { throw DeveloperServicesProblem.unreachable }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.httpBody = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)
        var headers = ["Content-Type": "text/x-xml-plist", "Accept": "text/x-xml-plist", "X-Mme-Client-Info": machine.clientInfo,
                       "User-Agent": identity.userAgent, "X-Xcode-Version": "14.2 (14C18)", "X-Apple-App-Info": "com.apple.gs.xcode.auth",
                       "X-Apple-GS-Token": session.token, "X-Apple-I-Identity-Id": session.accountID]
        headers.merge(machine.headers) { $1 }
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        let (data, response): (Data, HTTPURLResponse)
        do { (data, response) = try await transport.send(request) } catch {
            if case .change(let what) = kind { throw DeveloperServicesProblem.unknownOutcome(what) }
            throw DeveloperServicesProblem.unreachable
        }
        if response.statusCode == 401 { throw DeveloperServicesProblem.sessionEnded }
        guard let reply = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
            if case .change(let what) = kind, response.statusCode >= 500 { throw DeveloperServicesProblem.unknownOutcome(what) }
            throw DeveloperServicesProblem.appleChanged("HTTP \(response.statusCode) without a property list")
        }
        if let code = reply["resultCode"] as? Int, code != 0 {
            if code == 1100 { throw DeveloperServicesProblem.sessionEnded }       // "Your session has expired."
            let words = reply["userString"] as? String ?? reply["resultString"] as? String ?? "no reason given"
            throw DeveloperServicesProblem.refused(code: code, words: words)
        }
        return reply
    }

    private static func list(_ reply: [String: Any], _ key: String) -> [[String: Any]] { reply[key] as? [[String: Any]] ?? [] }
    private static func text(_ d: [String: Any], _ key: String) -> String { d[key] as? String ?? "" }

    public func teams() async throws -> [AppleTeam] {
        Self.list(try await call("listTeams"), "teams").map { t in
            let type = Self.text(t, "type")
            let memberships = Self.list(t, "memberships").map { Self.text($0, "name").lowercased() }
            // A company is paid; an individual is free when its only membership is the free one (or none is listed).
            let free = !["Company/Organization", "In-House"].contains(type) && (memberships.isEmpty || (memberships.count == 1 && memberships[0].contains("free")))
            return AppleTeam(id: Self.text(t, "teamId"), name: Self.text(t, "name"), isFree: free)
        }.filter { !$0.id.isEmpty }
    }

    public func devices(team: String) async throws -> [AppleDevice] {
        Self.list(try await call("listDevices", team: team), "devices").map {
            AppleDevice(id: Self.text($0, "deviceId"), udid: Self.text($0, "deviceNumber"), name: Self.text($0, "name"))
        }
    }

    public func appIDs(team: String) async throws -> [AppleAppID] {
        Self.list(try await call("listAppIds", team: team), "appIds").map {
            AppleAppID(id: Self.text($0, "appIdId"), identifier: Self.text($0, "identifier"), name: Self.text($0, "name"))
        }.filter { !$0.id.isEmpty }
    }

    /// Bootstrap requires a complete, explicitly present list, not the permissive
    /// display parser's empty-array fallback. No account changes.
    public func bootstrapSnapshot(team: String, certificateDER: Data, deviceUDID: String) async throws -> PortalSnapshot {
        let at = clock()
        let matches = try await teams().filter { $0.id == team }
        guard matches.count == 1, let selected = matches.first, !certificateDER.isEmpty,
              try await certificates(team: team).filter({ $0.content == certificateDER }).count == 1,
              try await devices(team: team).filter({ $0.udid.caseInsensitiveCompare(deviceUDID) == .orderedSame && !$0.id.isEmpty }).count == 1 else {
            throw AccountError.portalUnusable
        }
        let reply = try await call("listAppIds", team: team)
        guard reply["resultCode"] as? Int == 0,
              let rows = reply["appIds"] as? [[String: Any]],
              rows.allSatisfy({ !Self.text($0, "appIdId").isEmpty && !Self.text($0, "identifier").isEmpty }),
              Set(rows.map { Self.text($0, "appIdId") }).count == rows.count else { throw AccountError.portalUnusable }
        let ids = rows.map { Self.text($0, "identifier") }
        let snapshot = PortalSnapshot(team: team, takenAt: at, isComplete: true,
            identifiers: ids, remaining: selected.isFree ? max(0, 10 - ids.count) : nil)
        guard snapshot.isCurrent(team, at: clock()) else { throw AccountError.portalUnusable }
        return snapshot
    }

    public func certificates(team: String) async throws -> [AppleCertificate] {
        Self.list(try await call("listAllDevelopmentCerts", team: team), "certificates").map {
            AppleCertificate(serial: Self.text($0, "serialNumber").isEmpty ? Self.text($0, "serialNum") : Self.text($0, "serialNumber"),
                             name: Self.text($0, "name"), machineName: Self.text($0, "machineName"), content: $0["certContent"] as? Data ?? Data())
        }
    }

    /// Apple takes letters, digits and spaces in an App ID's name.
    static func appIDName(_ name: String) -> String {
        let kept = String(name.map { ($0.isASCII && ($0.isLetter || $0.isNumber)) ? $0 : " " })
        let words = kept.split(separator: " ").joined(separator: " ")
        return words.isEmpty ? "Continuum App" : String(words.prefix(60))
    }

    /// Makes one App ID. Only with the owner's consent for this identifier; sent once.
    public func addAppID(team: String, identifier: String, name: String, consent: AccountMutationConsent) async throws -> AppleAppID {
        guard consent.ownerConfirmed, consent.action == .registerAppID, consent.summary.contains(identifier) else {
            throw AccountError.consentRequired(.registerAppID)
        }
        let reply = try await call("addAppId", team: team, ["identifier": identifier, "name": Self.appIDName(name)],
                                   kind: .change("make the App ID \(identifier)"))
        guard let made = reply["appId"] as? [String: Any], Self.text(made, "identifier").lowercased() == identifier.lowercased(),
              !Self.text(made, "appIdId").isEmpty else { throw DeveloperServicesProblem.unknownOutcome("make the App ID \(identifier)") }
        return AppleAppID(id: Self.text(made, "appIdId"), identifier: Self.text(made, "identifier"), name: Self.text(made, "name"))
    }

    public func profileFile(team: String, appID: AppleAppID) async throws -> Data {
        let reply = try await call("downloadTeamProvisioningProfile", team: team, ["appIdId": appID.id])
        guard let file = (reply["provisioningProfile"] as? [String: Any])?["encodedProfile"] as? Data, !file.isEmpty else {
            throw DeveloperServicesProblem.appleChanged("no profile")
        }
        return file
    }
}

/// A fetched profile and what it says, checked against what was asked for.
public struct FetchedProfile: Sendable {
    public let file: Data
    public let metadata: ProfileMetadata
    public let madeAppID: Bool
}

extension AppleDeveloperServices {
    /// The development profile for `identifier` on the device `udid`: the device must already be registered; an
    /// App ID that's missing is made only with `consent`. The file is checked here for team, identifier and device;
    /// its signature is checked by the signing engine before it's used.
    public func profile(team: String, identifier: String, deviceUDID: String, consent: AccountMutationConsent?) async throws -> FetchedProfile {
        let wanted = deviceUDID.replacingOccurrences(of: "-", with: "").lowercased()
        guard try await devices(team: team).contains(where: { $0.udid.replacingOccurrences(of: "-", with: "").lowercased() == wanted }) else {
            throw DeveloperServicesProblem.deviceNotRegistered
        }
        var madeAppID = false
        let appID: AppleAppID
        if let found = try await appIDs(team: team).first(where: { $0.identifier.lowercased() == identifier.lowercased() }) {
            appID = found
        } else {
            guard let consent else { throw DeveloperServicesProblem.appIDMissing(identifier) }
            appID = try await addAppID(team: team, identifier: identifier, name: "Continuum " + (identifier.split(separator: ".").last.map(String.init) ?? "App"), consent: consent)
            madeAppID = true
        }
        let file = try await profileFile(team: team, appID: appID)
        let metadata = try ProfileReading.metadata(file, team: team, identifier: identifier, deviceUDID: deviceUDID)
        return FetchedProfile(file: file, metadata: metadata, madeAppID: madeAppID)
    }
}

/// Reads the property list inside a profile's signed envelope, without judging the signature.
enum ProfileReading {
    static func plist(_ file: Data) -> [String: Any]? {
        let bytes = [UInt8](file)
        let open = Array("<?xml".utf8), close = Array("</plist>".utf8)
        guard let start = find(open, in: bytes, from: 0), let end = find(close, in: bytes, from: start) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: Data(bytes[start..<(end + close.count)]), format: nil)) as? [String: Any]
    }

    static func find(_ needle: [UInt8], in hay: [UInt8], from: Int) -> Int? {
        guard needle.count <= hay.count else { return nil }
        var i = from
        while i + needle.count <= hay.count {
            if hay[i] == needle[0], Array(hay[i..<(i + needle.count)]) == needle { return i }
            i += 1
        }
        return nil
    }

    static func metadata(_ file: Data, team: String, identifier: String, deviceUDID: String) throws -> ProfileMetadata {
        guard let p = plist(file) else { throw DeveloperServicesProblem.profileMismatch("unreadable") }
        guard (p["TeamIdentifier"] as? [String])?.contains(team) == true else { throw DeveloperServicesProblem.profileMismatch("another team") }
        let entitlements = p["Entitlements"] as? [String: Any] ?? [:]
        let applicationIdentifier = entitlements["application-identifier"] as? String ?? ""
        guard applicationIdentifier.lowercased() == "\(team).\(identifier)".lowercased() else { throw DeveloperServicesProblem.profileMismatch("another app") }
        let devices = p["ProvisionedDevices"] as? [String] ?? []
        guard devices.contains(where: { $0.lowercased() == deviceUDID.lowercased() }) else { throw DeveloperServicesProblem.profileMismatch("not for this iPhone") }
        guard let uuid = p["UUID"] as? String, let expires = p["ExpirationDate"] as? Date else { throw DeveloperServicesProblem.profileMismatch("incomplete") }
        let serials: [String] = (p["DeveloperCertificates"] as? [Data] ?? []).compactMap { der in
            guard let certificate = SecCertificateCreateWithData(nil, der as CFData),
                  let serial = SecCertificateCopySerialNumberData(certificate, nil) as Data? else { return nil }
            return serial.map { String(format: "%02X", $0) }.joined()
        }
        return ProfileMetadata(uuid: uuid, team: team, applicationIdentifier: applicationIdentifier, expiresAt: expires,
                               certificateSerials: serials, deviceCount: devices.count, entitlementKeys: entitlements.keys.sorted())
    }
}
