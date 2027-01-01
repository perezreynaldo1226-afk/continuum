import Foundation
import Security

// Compile alongside the CONTINUUM ACCOUNT RULES section of the patched LiveContainer's
// LiveContainerSwiftUI/Continuum/ContinuumAccount.swift. Arguments: a folder of fixture files the runner made with
// openssl: good.json (a device file as private_anisette_mac.py writes it), pkcs8.json (the same key as PKCS #8),
// other-key.json (a key that isn't the certificate's), http.json, path.json, pin.json, schema.json; staged.json, the
// item SideStore's rules wrote for team T1 with serial.txt's certificate, and wrong-password.json, wrong-serial.json,
// no-key.json, truncated.json, the same item spoiled one way each.
@main struct ContinuumAccountRulesTests {
    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        func file(_ name: String) throws -> Data { try Data(contentsOf: folder.appendingPathComponent(name)) }
        func refused(_ name: String, _ problem: ContinuumServerFile.Problem) throws {
            do {
                _ = try ContinuumServerFile.read(try file(name))
                preconditionFailure("\(name) was accepted")
            } catch let error as ContinuumServerFile.Problem {
                precondition(error == problem, "\(name): \(error), not \(problem)")
            }
        }

        // The device file, as the Mac makes it, is read whole.
        let good = try ContinuumServerFile.read(try file("good.json"))
        precondition(good.origin.absoluteString == "https://192.168.50.10:8443")
        precondition(good.deviceKey.count == 97 && good.deviceKey.first == 0x04)
        // The key as SecKeyCreateWithData takes it, and its public half is the certificate's.
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                                         kSecAttrKeyClass as String: kSecAttrKeyClassPrivate]
        precondition(SecKeyCreateWithData(good.deviceKey as CFData, attributes as CFDictionary, nil) != nil)
        let pkcs8 = try ContinuumServerFile.read(try file("pkcs8.json"))
        precondition(pkcs8.deviceKey == good.deviceKey)

        try refused("other-key.json", .mismatch)
        try refused("pin.json", .authority)
        try refused("http.json", .origin)
        try refused("path.json", .origin)
        try refused("schema.json", .notTheFile)
        precondition((try? ContinuumServerFile.read(Data("{}".utf8))) == nil)

        for bad in ["https://192.168.50.10", "https://host:1/x", "https://host:1?q=1", "https://u:p@host:1", "ftp://host:1", "https://:1"] {
            precondition(ContinuumServerFile.origin(bad) == nil, bad)
        }
        precondition(ContinuumServerFile.origin("https://10.0.0.2:8443/")?.port == 8443)

        // Truncated or odd DER is refused, never read past its end.
        precondition(ContinuumServerFile.ecPrivateKey(sec1: Data([0x30, 0x05, 0x02, 0x01, 0x01])) == nil)
        precondition(ContinuumServerFile.element(Data([0x30, 0x82, 0xff])) == nil)
        precondition(ContinuumServerFile.element(Data([0x30, 0x10, 0x00])) == nil)

        // Serials, and what a revocation answer may be.
        precondition(ContinuumSerial.normal("00AB") == "ab")
        let listed = ContinuumPortalCertificate.list([
            ["serial": "ab", "name": "Continuum", "expires": 1.0, "signsContinuum": true, "revocable": false],
            ["serial": "12cd34", "name": "Other", "machine": "Mac", "expires": 2.0, "revocable": true],
            ["serial": "ef", "name": "Unplaced", "expires": 3.0, "revocable": false],
            ["serial": "5678ab", "name": "Used here", "expires": 4.0, "inUse": true, "revocable": true],
            ["name": "no serial"]])
        precondition(listed.map(\.serial) == ["ab", "12cd34", "ef", "5678ab"] && listed[1].machine == "Mac")
        precondition(ContinuumCertificateAnswer.confirmation("0012cd34") == "12CD34")
        func revoke(_ c: ContinuumPortalCertificate, signer: String? = "00AB", typed: String = "12cd34",
                    question: String? = "q1", team: String? = "T1") -> [String: Any]? {
            ContinuumCertificateAnswer.revoke(c, signer: signer, typed: typed, question: question, team: team)
        }
        let sent = revoke(listed[1])
        precondition(sent?["serial"] as? String == "12cd34" && sent?["question"] as? String == "q1" && sent?["team"] as? String == "T1")
        precondition(revoke(listed[1], typed: " 12CD34 ") != nil)
        precondition(revoke(listed[1], typed: "") == nil && revoke(listed[1], typed: "REVOKE") == nil && revoke(listed[1], typed: "2cd34") == nil)
        precondition(revoke(listed[1], signer: nil) == nil)
        precondition(revoke(listed[1], question: nil) == nil && revoke(listed[1], question: "") == nil)
        precondition(revoke(listed[1], team: nil) == nil && revoke(listed[1], team: "") == nil)
        precondition(revoke(listed[0], typed: "AB") == nil)            // Continuum's own
        precondition(revoke(listed[2], typed: "EF") == nil)            // not offered
        precondition(revoke(listed[3], typed: "5678AB") == nil)        // in use here
        // Either sign that it is Continuum's own is enough to refuse: its serial, or the sign-in's flag.
        let mislabelled = ContinuumPortalCertificate(serial: "AB", name: "x", machine: nil, expires: Date(), signsContinuum: false,
                                                     inUse: false, revocable: true)
        precondition(revoke(mislabelled, typed: "AB") == nil)
        let flagged = ContinuumPortalCertificate(serial: "cd", name: "x", machine: nil, expires: Date(), signsContinuum: true,
                                                 inUse: false, revocable: true)
        precondition(revoke(flagged, typed: "CD") == nil)

        // The certificate a sign-in hands over: read only whole, for this team, matching what's inside.
        let serial = ContinuumSerial.normal(String(decoding: try file("serial.txt"), as: UTF8.self))
        let pair = ContinuumSigningPair.decode(try file("staged.json"), team: "T1")
        precondition(pair?.serial == serial, "SideStore's item doesn't read back")
        let stagedItem = try file("staged.json")
        precondition(ContinuumSigningPair.decode(stagedItem, team: "T2") == nil)
        for spoiled in ["wrong-password.json", "wrong-serial.json", "no-key.json", "truncated.json"] {
            let item = try file(spoiled)
            precondition(ContinuumSigningPair.decode(item, team: "T1") == nil, spoiled)
        }
        precondition(ContinuumSigningPair.decode(Data("{}".utf8), team: "T1") == nil)

        // Sign-in and test signature, kept apart.
        var status = ContinuumAccountStatus()
        precondition(status.start() && !status.start())                          // one at a time
        precondition(!status.beginCheck())                                       // no check during a sign-in
        status.signInFailed("Wrong password", cancelled: false)
        precondition(status.signIn == .failed("Wrong password") && status.signature == .notChecked)
        precondition(!status.handedOver("ab"))                                   // a failed sign-in is never tested
        precondition(status.start()); status.signInFailed(nil, cancelled: true)
        precondition(status.signIn == .cancelled && status.signature == .notChecked && !status.ready)
        precondition(status.start() && !status.handedOver(nil))                  // handed over, but didn't check out
        precondition(status.signature == .notChecked && !status.busy)
        precondition(status.start() && status.handedOver("ab"))
        precondition(status.busy && !status.beginCheck() && !status.start())     // nothing else while testing
        status.checkEnded(serial: "old", fromSignIn: false, passed: true, why: nil)
        precondition(status.signature == .checking)                              // a stray result changes nothing
        status.trialEnded(passed: false, why: "Invalid")
        precondition(status.signature == .failed("Invalid") && !status.ready)
        if case .failed = status.signIn {} else { preconditionFailure("a failed test signature reads as signed in") }
        precondition(status.start() && status.handedOver("cd"))
        status.trialEnded(passed: true, why: nil)
        precondition(status.signIn == .signedIn(serial: "cd") && status.signature == .passed(serial: "cd", fromSignIn: true) && status.ready)
        precondition(status.start() && status.signature == .notChecked && !status.ready)  // a new attempt forgets the old result
        status.signInFailed("x", cancelled: false)
        precondition(status.beginCheck() && !status.beginCheck())                // one check at a time
        status.checkEnded(serial: nil, fromSignIn: false, passed: true, why: nil)
        precondition(status.signature == .passed(serial: nil, fromSignIn: false) && !status.ready)  // an old import isn't a sign-in
        status.checkEnded(serial: "cd", fromSignIn: true, passed: true, why: nil)
        precondition(!status.ready)                                              // not checking: ignored
        print("Account rules passed: the device file and the handed-over certificate are checked whole, a revocation is typed for one certificate, and only a passed test signature of a sign-in's certificate is ready.")
    }
}
