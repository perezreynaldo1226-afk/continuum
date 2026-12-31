// Continuum Settings: the topics and how a search finds them (cut from the patched ContinuumSettings.swift).
import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { failures += 1 } }

@main struct ContinuumSettingsTests {
    static func main() {
        let all = ContinuumSettingsTopic.allCases
        check(ContinuumSettingsTopic.matching("", primary: true) == all, "an empty search shows every topic, in order")
        check(ContinuumSettingsTopic.matching("   ", primary: true) == all, "a blank search is empty")
        check(!ContinuumSettingsTopic.matching("", primary: false).contains(.start), "an extra Continuum has no Getting Started")
        check(ContinuumSettingsTopic.matching("", primary: false).count == all.count - 1, "an extra Continuum keeps every other topic")
        for t in all {
            check(ContinuumSettingsTopic.matching(t.title, primary: true).contains(t), "\(t.title) is found by its title")
            check(ContinuumSettingsTopic.matching(t.title.uppercased(), primary: true).contains(t), "\(t.title) is found in capitals")
        }
        check(Set(all.map(\.symbol)).count == all.count, "each topic has its own symbol")
        let expect: [(String, ContinuumSettingsTopic)] = [
            ("certificate", .account), ("jit", .advanced), ("multitask", .advanced), ("add-ons", .advanced),
            ("strict", .privacy), ("hide", .privacy), ("storage", .storage), ("container", .storage),
            ("list", .appearance), ("renew", .renewal), ("licence", .about), ("SideStore", .about), (" pairing ", .start)]
        for (q, t) in expect {
            check(ContinuumSettingsTopic.matching(q, primary: true).contains(t), "\"\(q)\" finds \(t.title)")
        }
        check(ContinuumSettingsTopic.matching("pairing", primary: false).isEmpty, "a search can't bring back Getting Started in an extra Continuum")
        check(ContinuumSettingsTopic.matching("zzqx", primary: true).isEmpty, "an unknown word finds nothing")
        check(ContinuumSettingsTopic.matching("certificate", primary: true) == [.account], "\"certificate\" finds only Signing")
        if failures > 0 { print("\(failures) Continuum Settings test(s) failed."); exit(1) }
        print("All Continuum Settings tests passed.")
    }
}
