import Foundation
import Security

// Compile alongside the CONTINUUM ACCOUNT RULES section of the patched LiveContainer's
// LiveContainerSwiftUI/Continuum/ContinuumAccount.swift. Arguments: a folder of fixture files the runner made with
// openssl: good.json (a device file as private_anisette_mac.py writes it), pkcs8.json (the same key as PKCS #8),
// other-key.json (a key that isn't the certificate's), and http.json, path.json, pin.json, schema.json.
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
            ["serial": "cd", "name": "Other", "expires": 2.0, "signsContinuum": false, "revocable": true],
            ["serial": "ef", "name": "Unplaced", "expires": 3.0, "signsContinuum": false, "revocable": false],
            ["name": "no serial"]])
        precondition(listed.map(\.serial) == ["ab", "cd", "ef"])
        precondition(ContinuumCertificateAnswer.revoke(listed[1], signer: "00AB")?["serial"] as? String == "cd")
        precondition(ContinuumCertificateAnswer.revoke(listed[1], signer: nil) == nil)
        precondition(ContinuumCertificateAnswer.revoke(listed[0], signer: "ab") == nil)
        precondition(ContinuumCertificateAnswer.revoke(listed[2], signer: "ab") == nil)
        // Either sign that it is Continuum's own is enough to refuse: its serial, or the sign-in's flag.
        let mislabelled = ContinuumPortalCertificate(serial: "AB", name: "x", expires: Date(), signsContinuum: false, revocable: true)
        precondition(ContinuumCertificateAnswer.revoke(mislabelled, signer: "ab") == nil)
        let flagged = ContinuumPortalCertificate(serial: "cd", name: "x", expires: Date(), signsContinuum: true, revocable: true)
        precondition(ContinuumCertificateAnswer.revoke(flagged, signer: "ab") == nil)
        print("Account rules passed: the device file is checked whole, and Continuum's own certificate is never sent for revocation.")
    }
}
