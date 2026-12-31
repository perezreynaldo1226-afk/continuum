// Continuum Settings: the topics and how a search finds them (cut from the patched ContinuumSettings.swift).
import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { failures += 1 } }

@main struct ContinuumSettingsTests {
    static func main() {
        let all = ContinuumSettingsTopic.allCases
        let main = ContinuumSettingsEligibility(extraCopy: false, hasAppGroup: true)
        let extra = ContinuumSettingsEligibility(extraCopy: true, hasAppGroup: true)
        let lone = ContinuumSettingsEligibility(extraCopy: false, hasAppGroup: false)
        let extraNoGroup = ContinuumSettingsEligibility(extraCopy: true, hasAppGroup: false)
        // What the engine's Settings offers on each kind of copy (LCSettingsView at the pinned base).
        check(main.signing && main.gettingStarted && main.storage && main.moreContinuums && main.moreContinuumsUsable && main.signingCheck,
              "the main Continuum with its group: everything")
        check(lone.signing && lone.storage && !lone.moreContinuums && !lone.moreContinuumsUsable && lone.signingCheck,
              "no app group: no management of more Continuums, the signing check stays with the certificate")
        check(!extra.signing && !extra.gettingStarted && !extra.storage && extra.moreContinuums && !extra.moreContinuumsUsable && extra.signingCheck,
              "an extra Continuum: no certificate, setup or storage; more Continuums shown but not usable; the signing check")
        check(!extraNoGroup.signing && !extraNoGroup.moreContinuums && !extraNoGroup.signingCheck,
              "an extra Continuum without a group: no management and no signing check")
        check(!ContinuumSettingsTopic.matching("", where: extra).contains(.account), "an extra Continuum has no Signing")
        check(!ContinuumSettingsTopic.matching("certificate", where: extraNoGroup).contains(.account), "a search can't bring Signing back")
        check(ContinuumSettingsTopic.matching("", where: lone) == all, "the main Continuum without a group keeps every topic")
        check(ContinuumSettingsTopic.matching("", where: main) == all, "an empty search shows every topic, in order")
        check(ContinuumSettingsTopic.matching("   ", where: main) == all, "a blank search is empty")
        check(!ContinuumSettingsTopic.matching("", where: extra).contains(.start), "an extra Continuum has no Getting Started")
        check(ContinuumSettingsTopic.matching("", where: extra).count == all.count - 2, "an extra Continuum keeps every other topic")
        for t in all {
            check(ContinuumSettingsTopic.matching(t.title, where: main).contains(t), "\(t.title) is found by its title")
            check(ContinuumSettingsTopic.matching(t.title.uppercased(), where: main).contains(t), "\(t.title) is found in capitals")
        }
        check(Set(all.map(\.symbol)).count == all.count, "each topic has its own symbol")
        let expect: [(String, ContinuumSettingsTopic)] = [
            ("certificate", .account), ("jit", .advanced), ("multitask", .advanced), ("add-ons", .advanced),
            ("strict", .privacy), ("hide", .privacy), ("storage", .storage), ("container", .storage),
            ("list", .appearance), ("renew", .renewal), ("licence", .about), ("SideStore", .about), (" pairing ", .start)]
        for (q, t) in expect {
            check(ContinuumSettingsTopic.matching(q, where: main).contains(t), "\"\(q)\" finds \(t.title)")
        }
        check(ContinuumSettingsTopic.matching("pairing", where: extra).isEmpty, "a search can't bring back Getting Started in an extra Continuum")
        check(ContinuumSettingsTopic.matching("zzqx", where: main).isEmpty, "an unknown word finds nothing")
        check(ContinuumSettingsTopic.matching("certificate", where: main) == [.account], "\"certificate\" finds only Signing")
        if failures > 0 { print("\(failures) Continuum Settings test(s) failed."); exit(1) }
        print("All Continuum Settings tests passed.")
    }
}
