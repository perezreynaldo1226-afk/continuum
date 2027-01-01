import Foundation

// Compile alongside the CONTINUUM CERTIFICATE RULES section of the patched SideStore's
// SideStore/Continuum/ContinuumAccount.swift. Which certificates the sign-in may ever offer to revoke.
@main struct ContinuumCertificateRulesTests {
    static func main() {
        let signer = "00AB12"
        // Serials are compared as Apple and the keychain both write them.
        precondition(ContinuumSerial.normal("00AB12") == "ab12" && ContinuumSerial.normal("ab:12") == "ab12")
        precondition(ContinuumSerial.normal("000") == "0" && ContinuumSerial.normal("") == "0")

        // Continuum's own certificate is never revocable; the others are, once Continuum's is known and listed.
        precondition(ContinuumCertificateRules.revocable(["ab12", "CD34"], signer: signer) == ["cd34"])
        // Continuum couldn't tell which certificate signs it: nothing may be revoked.
        precondition(ContinuumCertificateRules.revocable(["ab12", "cd34"], signer: nil).isEmpty)
        // Continuum's certificate isn't on the list: nobody can place the others, so nothing may be revoked.
        precondition(ContinuumCertificateRules.revocable(["cd34", "ef56"], signer: signer).isEmpty)
        precondition(ContinuumCertificateRules.revocable([], signer: signer).isEmpty)

        // Checked again on a list read just before revoking.
        precondition(ContinuumCertificateRules.mayRevoke("CD34", current: ["ab12", "cd34"], signer: signer))
        precondition(!ContinuumCertificateRules.mayRevoke("ab12", current: ["ab12", "cd34"], signer: signer))
        precondition(!ContinuumCertificateRules.mayRevoke("00ab12", current: ["ab12", "cd34"], signer: "AB12"))
        // Gone since it was chosen.
        precondition(!ContinuumCertificateRules.mayRevoke("cd34", current: ["ab12"], signer: signer))
        // The signer is gone from the fresh list: nothing.
        precondition(!ContinuumCertificateRules.mayRevoke("cd34", current: ["cd34"], signer: signer))
        precondition(!ContinuumCertificateRules.mayRevoke("cd34", current: ["ab12", "cd34"], signer: nil))

        precondition(ContinuumCertificateChoice.revoke(serial: "cd34") != .create)
        print("Certificate rules passed: Continuum's own certificate, or any when it is unknown, is never revocable.")
    }
}
