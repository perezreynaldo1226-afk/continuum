import CryptoKit
import Foundation

extension UpdateContractTests {
    static func firstLaunches() throws {
        let attempt = UUID(), key = Curve25519.Signing.PrivateKey(), host = "com.example.continuum.TEAM123456"
        let marker = FirstLaunch.Marker(attempt: attempt, key: key.publicKey.rawRepresentation)
        let start = Int(now.timeIntervalSince1970)
        func part(_ suffix: String) -> FirstLaunch.Part {
            .init(identifier: host + suffix, team: "TEAM123456", certificate: String(repeating: "a", count: 64), code: String(repeating: "b", count: 40),
                  groups: ["group.x"], profile: String(repeating: "c", count: 64), until: start + 9)
        }
        func observed(_ identifier: String = host, _ parts: [UpdateRole: FirstLaunch.Part]? = nil) -> FirstLaunch.Observed {
            .init(identifier: identifier, sequence: 7, release: String(repeating: "d", count: 64), os: "27.3.1", build: "24C101", boot: "boot",
                  parts: parts ?? [.host: part(""), .liveProcess: part(".LiveProcess")])
        }
        func file(_ change: (inout [String: Any]) -> Void = { _ in }, by signer: Curve25519.Signing.PrivateKey? = nil, name: String? = nil, context: Data = FirstLaunch.context) throws -> Data {
            var asked: [String: Any] = ["schema": 1, "attempt": attempt.uuidString, "nonce": Data(repeating: 5, count: 32).base64EncodedString(), "identifier": host,
                                        "issued": start - 10, "until": start + 600]
            change(&asked)
            let payload = try JSONSerialization.data(withJSONObject: asked)
            return try JSONEncoder().encode(SignedFile(keyID: name ?? attempt.uuidString, payload: payload, signature: (signer ?? key).signature(for: context + payload)))
        }
        func refused(_ error: FirstLaunchError, _ what: String, _ file: Data, _ seen: FirstLaunch.Observed = observed()) throws {
            do { _ = try FirstLaunch.answer(file, marker: marker, observed: seen, now: now) } catch let found as FirstLaunchError {
                return try require(found == error, "\(what): \(found)")
            }
            throw Failure.assertion(what + ": answered")
        }

        let question = try file(), answer = try FirstLaunch.answer(question, marker: marker, observed: observed(), now: now)
        try require(try FirstLaunch.answer(question, marker: marker, observed: observed(), now: now) == answer, "a lost answer can be written again")
        let told = try JSONSerialization.jsonObject(with: answer) as! [String: Any], parts = told["parts"] as! [String: [String: Any]]
        let payload = try JSONDecoder().decode(SignedFile.self, from: question).payload
        try require(told["nonce"] as? String == Data(repeating: 5, count: 32).base64EncodedString() && told["attempt"] as? String == attempt.uuidString &&
                    told["challenge"] as? String == updateHex(SHA256.hash(data: payload)), "the answer belongs to the question")
        try require(Set(parts.keys) == ["host", "liveProcess"] && Set(parts["host"]!.keys) == ["identifier", "team", "certificate", "code", "groups", "profile", "until"],
                    "only names, dates and hashes are told")
        // What is missing or wrong is told as it is.
        let less = try JSONSerialization.jsonObject(with: FirstLaunch.answer(question, marker: marker, observed: observed(host, [.host: part("")]), now: now)) as! [String: Any]
        try require((less["parts"] as! [String: Any]).count == 1, "a missing part is not made up")

        try refused(.unreadable, "damaged", Data("{".utf8))
        try refused(.unreadable, "too large", question + Data(repeating: 32, count: FirstLaunch.maxBytes))
        try refused(.notFromSetup, "another key", file(by: .init()))
        try refused(.notFromSetup, "another attempt's name", file(name: UUID().uuidString))
        try refused(.notFromSetup, "a signature for something else", file(context: UpdateTrust.context))
        try refused(.unreadable, "another form", file { $0["schema"] = 2 })
        try refused(.unreadable, "a short nonce", file { $0["nonce"] = "AAAA" })
        try refused(.otherCopy, "another attempt", file { $0["attempt"] = UUID().uuidString })
        try refused(.otherCopy, "another app", file { $0["identifier"] = "com.other" })
        try refused(.otherCopy, "asked in another app", question, observed("com.other"))
        try refused(.expired, "over", file { $0["until"] = start })
        try refused(.expired, "from the future", file { $0["issued"] = start + 301 })
        try refused(.expired, "open for too long", file { $0["until"] = start + 3700 })
        try refused(.expired, "backwards", file { $0["issued"] = start + 100; $0["until"] = start + 50 })
        for (from, to) in [(Int.min, Int.max), (Int.min, start + 600), (-1, start), (-1, Int.max), (Int.max, Int.min), (Int.max, Int.max), (0, Int.max), (start, Int.max), (Int.max - 1, Int.max)] {
            try refused(.expired, "times at the edge: \(from), \(to)", file { $0["issued"] = from; $0["until"] = to })
        }
        try refused(.unreadable, "a time that is no whole number", file { $0["until"] = 1e30 })
        print("PASS: first launch")
    }
}
