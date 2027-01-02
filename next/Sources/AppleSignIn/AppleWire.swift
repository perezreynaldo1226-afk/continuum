// How Apple's sign-in service frames its messages: XML property lists with a versioned header, answers that
// carry a Status. Continuum's own code; the framing and the error codes are Apple's.

import Foundation

public enum SignInProblem: Error, Equatable, Sendable {
    case unknownAccount, wrongPassword, wrongCode, accountLocked, cancelled, noPlaceForCode
    case slowDown, appleUnavailable, notApple
    case machineRefused(Int)
    case appleSaidNo(Int)
    case appleChanged(String)
    case noSignInInProgress

    public var words: String {
        switch self {
        case .unknownAccount: return "There's no Apple Account with that email."
        case .wrongPassword: return "That password isn't right."
        case .wrongCode: return "That code isn't right. Check it and try again."
        case .accountLocked: return "Apple has locked this Apple Account. Unlock it at iforgot.apple.com, then try again."
        case .cancelled: return "Sign-in stopped."
        case .noPlaceForCode: return "This Apple Account has no trusted phone number or device to send a code to."
        case .slowDown: return "Apple wants a pause before the next sign-in. Wait a while: trying again now makes the wait longer."
        case .appleUnavailable: return "Apple's sign-in isn't answering right now. Try again later."
        case .notApple: return "The answer didn't prove it came from Apple, so Continuum stopped."
        case .machineRefused(let code): return "Apple didn't accept the sign-in server's Mac identity (\(code)). Check the private server."
        case .appleSaidNo(let code): return "Apple turned the sign-in down (code \(code))."
        case .appleChanged(let what): return "Apple answered with \(what). Continuum stopped without changing anything."
        case .noSignInInProgress: return "Start signing in again."
        }
    }
}

enum AppleWire {
    static func envelope(_ request: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["Header": ["Version": "1.0.1"], "Request": request], format: .xml, options: 0)
    }

    /// A property-list dictionary. Apple sometimes sends a bare <dict> with no <plist> around it.
    static func dictionary(_ data: Data) -> [String: Any]? {
        if let d = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] { return d }
        guard let text = String(data: data, encoding: .utf8), text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<dict") else { return nil }
        return (try? PropertyListSerialization.propertyList(from: Data("<plist version=\"1.0\">\(text)</plist>".utf8), format: nil)) as? [String: Any]
    }

    /// The answer inside Apple's envelope.
    static func answer(_ data: Data) -> [String: Any]? {
        dictionary(data).map { $0["Response"] as? [String: Any] ?? $0 }
    }

    static func status(_ answer: [String: Any]) -> [String: Any] { answer["Status"] as? [String: Any] ?? [:] }

    /// Apple's error code, turned into a problem Continuum can explain.
    static func problem(_ answer: [String: Any]) -> SignInProblem? {
        guard let code = status(answer)["ec"] as? Int, code != 0 else { return nil }
        switch code {
        case -20970: return .unknownAccount
        case -20101, -22406: return .wrongPassword
        case -21669: return .wrongCode
        case -20209: return .accountLocked
        case -80045, -80046, -23782, -22410, -29004: return .machineRefused(code)
        default: return .appleSaidNo(code)
        }
    }

    static func data(_ answer: [String: Any], _ key: String) throws -> [UInt8] {
        guard let d = answer[key] as? Data, !d.isEmpty else { throw SignInProblem.appleChanged("an answer without \(key)") }
        return Array(d)
    }
}

/// The sign-in server's headers for this moment, whatever their case.
struct MachineIdentity {
    let otp: String, machine: String, device: String, routing: String, clientInfo: String, serial: String?

    init(_ headers: [String: String]) throws {
        var byName = [String: String]()
        for (k, v) in headers where !v.isEmpty { byName[k.lowercased()] = v }
        func required(_ name: String) throws -> String {
            guard let v = byName[name.lowercased()] else { throw SignInProblem.appleChanged("a sign-in server answer without \(name)") }
            return v
        }
        otp = try required("X-Apple-I-MD"); machine = try required("X-Apple-I-MD-M")
        device = try required("X-Mme-Device-Id"); clientInfo = try required("X-MMe-Client-Info")
        routing = byName["x-apple-i-md-rinfo"] ?? "17106176"
        serial = byName["x-apple-i-srl-no"]
    }

    var headers: [String: String] {
        var h = ["X-Apple-I-MD": otp, "X-Apple-I-MD-M": machine, "X-Mme-Device-Id": device]
        h["X-Apple-I-SRL-NO"] = serial
        return h
    }

    /// The "cpd" dictionary each sign-in request carries: the machine's headers and fixed client flags.
    var clientData: [String: Any] {
        var d: [String: Any] = ["bootstrap": "true", "icscrec": "true", "loc": "en_US", "pbe": "false", "prkgen": "true", "svct": "iCloud"]
        headers.forEach { d[$0.key] = $0.value }
        return d
    }
}
