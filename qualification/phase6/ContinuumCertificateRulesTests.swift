import Foundation

// Compile alongside the CONTINUUM CERTIFICATE RULES section of the patched SideStore's
// SideStore/Continuum/ContinuumAccount.swift. Which certificates the sign-in may ever offer to revoke, what answer
// it accepts, and the one-time consent every revocation needs. Arguments: a PKCS #12 file, its password, its
// serial, and where to write the item the sign-in hands to Continuum (ContinuumAccountRulesTests reads it back).
@main struct ContinuumCertificateRulesTests {
    static func main() throws {
        let signer = "00AB12"
        // Serials are compared as Apple and the keychain both write them.
        precondition(ContinuumSerial.normal("00AB12") == "ab12" && ContinuumSerial.normal("ab:12") == "ab12")
        precondition(ContinuumSerial.normal("000") == "0" && ContinuumSerial.normal("") == "0")

        // Continuum's own certificate is never offered; the others are, once Continuum's is known and listed.
        precondition(ContinuumCertificateRules.revocable(["ab12", "CD34"], signer: signer, protected: []) == ["cd34"])
        // Continuum couldn't tell which certificate signs it: nothing is offered.
        precondition(ContinuumCertificateRules.revocable(["ab12", "cd34"], signer: nil, protected: []).isEmpty)
        // Continuum's certificate isn't on the list: nobody can place the others, so nothing is offered.
        precondition(ContinuumCertificateRules.revocable(["cd34", "ef56"], signer: signer, protected: []).isEmpty)
        precondition(ContinuumCertificateRules.revocable([], signer: signer, protected: []).isEmpty)
        // In use by apps here, or by SideStore's own (protected, in any spelling): never offered.
        precondition(ContinuumCertificateRules.revocable(["ab12", "cd34", "ef56"], signer: signer, protected: ["00EF56"]) == ["cd34"])
        precondition(ContinuumCertificateRules.revocable(["ab12", "cd34"], signer: signer, protected: ["cd34"]).isEmpty)
        // A serial listed twice can't be told apart: not offered.
        precondition(ContinuumCertificateRules.revocable(["ab12", "cd34", "00CD34"], signer: signer, protected: []).isEmpty)
        precondition(ContinuumCertificateRules.revocable(["ab12", "cd34", "cd34", "ef56"], signer: signer, protected: []) == ["ef56"])

        // Checked again on a list read just before revoking.
        precondition(ContinuumCertificateRules.mayRevoke("CD34", current: ["ab12", "cd34"], signer: signer, protected: []))
        precondition(!ContinuumCertificateRules.mayRevoke("ab12", current: ["ab12", "cd34"], signer: signer, protected: []))
        precondition(!ContinuumCertificateRules.mayRevoke("00ab12", current: ["ab12", "cd34"], signer: "AB12", protected: []))
        precondition(!ContinuumCertificateRules.mayRevoke("cd34", current: ["ab12"], signer: signer, protected: []))  // gone
        precondition(!ContinuumCertificateRules.mayRevoke("cd34", current: ["cd34"], signer: signer, protected: []))  // signer gone
        precondition(!ContinuumCertificateRules.mayRevoke("cd34", current: ["ab12", "cd34"], signer: nil, protected: []))
        precondition(!ContinuumCertificateRules.mayRevoke("cd34", current: ["ab12", "cd34"], signer: signer, protected: ["cd34"]))
        precondition(!ContinuumCertificateRules.mayRevoke("cd34", current: ["ab12", "cd34", "cd34"], signer: signer, protected: []))

        // The answer: for this question and team, of an offered serial. Anything else revokes nothing.
        let offered = ["cd34"]
        func choice(_ answer: [String: Any]) -> Result<ContinuumCertificateChoice, ContinuumCertificateRefusal> {
            do { return .success(try ContinuumCertificateRules.choice(answer, question: "q1", team: "T1", offered: offered)) }
            catch let refusal as ContinuumCertificateRefusal { return .failure(refusal) }
            catch { preconditionFailure("\(error)") }
        }
        precondition(choice(["action": "create"]) == .success(.create))
        precondition(choice(["action": "revoke", "serial": "00CD34", "question": "q1", "team": "T1"]) == .success(.revoke(serial: "cd34")))
        precondition(choice(["action": "revoke", "serial": "cd34", "question": "q0", "team": "T1"]) == .failure(.notOffered))  // stale
        precondition(choice(["action": "revoke", "serial": "cd34", "team": "T1"]) == .failure(.notOffered))
        precondition(choice(["action": "revoke", "serial": "cd34", "question": "q1", "team": "T2"]) == .failure(.notOffered))
        precondition(choice(["action": "revoke", "serial": "ab12", "question": "q1", "team": "T1"]) == .failure(.notOffered))
        precondition(choice(["action": "revoke", "question": "q1", "team": "T1"]) == .failure(.notOffered))
        precondition(choice([:]) == .failure(.cancelled))
        precondition(choice(["action": "revokeAll"]) == .failure(.cancelled))

        // Consent: this team and serial, once. A wrong or second request uses it up and gets nothing.
        let consent = ContinuumRevocationConsent()
        precondition(!consent.take(team: "T1", serial: "cd34"))
        consent.grant(team: "T1", serial: "00CD34")
        precondition(consent.take(team: "T1", serial: "cd34"))
        precondition(!consent.take(team: "T1", serial: "cd34"))  // never replayed
        consent.grant(team: "T1", serial: "cd34")
        precondition(!consent.take(team: "T1", serial: "ef56"))
        precondition(!consent.take(team: "T1", serial: "cd34"))  // the wrong request used it up
        consent.grant(team: "T1", serial: "cd34")
        precondition(!consent.take(team: "T2", serial: "cd34"))
        consent.grant(team: "T1", serial: "cd34")
        consent.clear()
        precondition(!consent.take(team: "T1", serial: "cd34"))

        // The item handed to Continuum: both halves together, for one team.
        let arguments = CommandLine.arguments
        let p12 = try Data(contentsOf: URL(fileURLWithPath: arguments[1]))
        let pair = ContinuumSigningPair(team: "T1", serial: ContinuumSerial.normal(arguments[3]), password: arguments[2], p12: p12)
        precondition(ContinuumSigningPair.group(team: "T1") == "T1.com.kdt.livecontainer.shared")
        try pair.encoded().write(to: URL(fileURLWithPath: arguments[4]))
        print("Certificate rules passed: nothing in use or unplaceable is offered, and a revocation needs this sign-in's one consent.")
    }
}
