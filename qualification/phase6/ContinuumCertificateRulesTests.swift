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

        // Only a certificate identified as one Continuum requested on this iPhone is offered; never Continuum's own.
        let mine: Set<String> = ["CD34", "ef56", "ab12"]
        func revocable(_ serials: [String], signer: String?, protected: Set<String> = [], identified: Set<String> = mine) -> [String] {
            ContinuumCertificateRules.revocable(serials, signer: signer, protected: protected, identified: identified)
        }
        precondition(revocable(["ab12", "CD34"], signer: signer) == ["cd34"])
        // One nobody can place (made by another tool, another computer) is never offered, whatever the owner types.
        precondition(revocable(["ab12", "cd34", "9999"], signer: signer) == ["cd34"])
        precondition(revocable(["ab12", "cd34"], signer: signer, identified: []).isEmpty)
        // Continuum couldn't tell which certificate signs it: nothing is offered.
        precondition(revocable(["ab12", "cd34"], signer: nil).isEmpty)
        // Continuum's certificate isn't on the list, or is listed twice: it isn't uniquely placed, so nothing is offered.
        precondition(revocable(["cd34", "ef56"], signer: signer).isEmpty)
        precondition(revocable(["ab12", "00AB12", "cd34"], signer: signer).isEmpty)
        precondition(revocable([], signer: signer).isEmpty)
        // In use by apps here, or by SideStore's own (protected, in any spelling): never offered.
        precondition(revocable(["ab12", "cd34", "ef56"], signer: signer, protected: ["00EF56"]) == ["cd34"])
        precondition(revocable(["ab12", "cd34"], signer: signer, protected: ["cd34"]).isEmpty)
        // A serial listed twice can't be told apart: not offered.
        precondition(revocable(["ab12", "cd34", "00CD34"], signer: signer).isEmpty)
        precondition(revocable(["ab12", "cd34", "cd34", "ef56"], signer: signer) == ["ef56"])

        // Checked again on a list read just before revoking.
        func mayRevoke(_ serial: String, _ current: [String], signer: String? = signer, protected: Set<String> = [],
                       identified: Set<String> = mine) -> Bool {
            ContinuumCertificateRules.mayRevoke(serial, current: current, signer: signer, protected: protected, identified: identified)
        }
        precondition(mayRevoke("CD34", ["ab12", "cd34"]))
        precondition(!mayRevoke("CD34", ["ab12", "cd34"], identified: []))  // no longer identified
        precondition(!mayRevoke("ab12", ["ab12", "cd34"]))
        precondition(!mayRevoke("00ab12", ["ab12", "cd34"], signer: "AB12"))
        precondition(!mayRevoke("cd34", ["ab12"]))  // gone
        precondition(!mayRevoke("cd34", ["cd34"]))  // signer gone
        precondition(!mayRevoke("cd34", ["ab12", "cd34"], signer: nil))
        precondition(!mayRevoke("cd34", ["ab12", "cd34"], protected: ["cd34"]))
        precondition(!mayRevoke("cd34", ["ab12", "cd34", "cd34"]))

        // Identified: the name Continuum's own sign-in gives a certificate it requests on this iPhone, exactly.
        precondition(ContinuumCertificateRules.madeHere(machineName: "SideStore - Rey's iPhone", deviceName: "iPhone"))
        precondition(!ContinuumCertificateRules.madeHere(machineName: "SideStore - Rey's iPhone", deviceName: "iPad"))
        precondition(!ContinuumCertificateRules.madeHere(machineName: "iloader", deviceName: "iPhone"))
        precondition(!ContinuumCertificateRules.madeHere(machineName: "AltStore", deviceName: "iPhone"))
        precondition(!ContinuumCertificateRules.madeHere(machineName: "MacBook", deviceName: "iPhone"))
        precondition(!ContinuumCertificateRules.madeHere(machineName: nil, deviceName: "iPhone"))
        precondition(!ContinuumCertificateRules.madeHere(machineName: "SideStore - x's ", deviceName: ""))
        // And recorded by this Continuum when it requested it: the same name from SideStore on another iPhone isn't enough.
        let defaults = UserDefaults(suiteName: "continuum-certificate-rules-test")!
        defaults.removePersistentDomain(forName: "continuum-certificate-rules-test")
        precondition(ContinuumCertificateRules.requested(team: "T1", in: defaults).isEmpty)
        ContinuumCertificateRules.recordRequested("00CD34", team: "T1", in: defaults)
        precondition(ContinuumCertificateRules.requested(team: "T1", in: defaults) == ["cd34"])
        precondition(ContinuumCertificateRules.requested(team: "T2", in: defaults).isEmpty)
        let recorded = ContinuumCertificateRules.requested(team: "T1", in: defaults)
        precondition(ContinuumCertificateRules.identified(serial: "CD34", machineName: "SideStore - R's iPhone", deviceName: "iPhone", requested: recorded))
        precondition(!ContinuumCertificateRules.identified(serial: "ef56", machineName: "SideStore - R's iPhone", deviceName: "iPhone", requested: recorded))
        precondition(!ContinuumCertificateRules.identified(serial: "cd34", machineName: "iloader", deviceName: "iPhone", requested: recorded))
        defaults.removePersistentDomain(forName: "continuum-certificate-rules-test")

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
