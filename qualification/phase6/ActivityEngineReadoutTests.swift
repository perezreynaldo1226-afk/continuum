import Foundation

// Compile with ActivityEvidence, ActivityEngineReadout and the actual engine
// ContinuumRenewalReport / ContinuumRenewalFile definitions, not a mocked enum.
@main struct ActivityEngineReadoutTests {
    static func main() {
        let now = Date(timeIntervalSince1970: 100_000)
        let earlier = now.addingTimeInterval(-60)
        let date = now.addingTimeInterval(86_400)
        let guestDate = now.addingTimeInterval(3600)
        let manager = ContinuumRenewalReport.App(id: "manager", name: "Manager", isManager: true,
                                                expiry: date, readAt: earlier)
        let other = ContinuumRenewalReport.App(id: "other", name: "Other", expiry: guestDate)
        var report = ContinuumRenewalReport(id: UUID(), finishedAt: earlier, apps: [manager, other])
        typealias R = ActivityEngineReadout
        func read(_ report: ContinuumRenewalReport?, _ state: R.Maintenance = .idle,
                  problem: Bool = false) -> R {
            R.make(report: report, maintenance: state, working: false, problemReported: problem, now: now)
        }
        precondition(read(report).evidence.expiry == .deviceObservation(expiry: date, observedAt: earlier))
        precondition(read(report).evidence.state == .recorded)
        precondition(read(report, .unavailable).evidence.state == .notChecked)
        precondition(read(report, .reserved).evidence.state == .inProgress)
        precondition(read(report, .unresolved).evidence.state == .outcomeUnknown)
        precondition(read(nil, .unresolved).evidence.state == .outcomeUnknown)
        precondition(read(nil).evidence.state == .notChecked)
        precondition(read(report, problem: true).evidence.state == .notChecked)
        report.apps = [other]
        precondition(read(report).evidence.expiry == .notReported)
        precondition(read(report).evidence.state == .notChecked)
        report.apps = [manager, .init(id: "second", name: "Second", isManager: true, expiry: date)]
        precondition(read(report).evidence.expiry == .notReported)
        report.apps = [manager, other]
        report.apps[1].held = .newCertificate
        precondition(read(report).evidence.state == .needsAttention)
        report.items = [.init(notice: .checkLastRenewal)]
        precondition(read(report).evidence.state == .outcomeUnknown)
        report.items = []
        report.apps[1].held = nil
        for notice in ContinuumRenewalReport.Notice.allCases {
            report.items = [.init(notice: notice)]
            let expected: ActivityEvidence.State
            switch notice {
            case .checkLastRenewal, .unverified: expected = .outcomeUnknown
            case .offline, .cellular, .busy, .failed: expected = .notChecked
            default: expected = .needsAttention
            }
            precondition(read(report).evidence.state == expected)
        }
        print("Activity engine adapter fixtures passed")
    }
}
