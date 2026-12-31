import Foundation

// Standalone fixture checks. Run on a Mac:
// swiftc ActivityEvidence.swift ActivityEvidenceTests.swift -o /tmp/activity-evidence-tests
// /tmp/activity-evidence-tests
@main struct ActivityEvidenceTests {
    static func main() {
        let now = Date(timeIntervalSince1970: 100_000)
        let earlier = now.addingTimeInterval(-60)
        let expiry = now.addingTimeInterval(86_400)
        typealias E = ActivityEvidence
        func project(_ observation: E.Observation? = nil, working: Bool = false,
                     unresolved: Bool = false) -> E {
            E.project(observation: observation, working: working, unresolved: unresolved,
                      now: now, staleAfter: 86_400)
        }
        let recorded = E.Observation(reportedAt: earlier, expiry: expiry,
                                     profileReadAt: nil, issue: nil)
        precondition(project().state == .notChecked)
        precondition(project(recorded).state == .recorded)
        precondition(project(recorded).expiry == .storeRecord(expiry))
        precondition(project(recorded, working: true).state == .inProgress)
        precondition(project(recorded, working: true, unresolved: true).state == .outcomeUnknown)
        precondition(project(nil, unresolved: true).state == .outcomeUnknown)
        let observed = E.Observation(reportedAt: earlier, expiry: expiry,
                                     profileReadAt: earlier, issue: nil)
        precondition(project(observed).expiry == .deviceObservation(expiry: expiry, observedAt: earlier))
        let invalidRead = E.Observation(reportedAt: earlier, expiry: expiry,
                                        profileReadAt: now, issue: nil)
        precondition(project(invalidRead).expiry == .storeRecord(expiry))
        let stale = E.Observation(reportedAt: now.addingTimeInterval(-86_401),
                                   expiry: expiry, profileReadAt: nil, issue: nil)
        precondition(project(stale).state == .notChecked)
        precondition(project(stale).lastReportIsStale)
        let future = E.Observation(reportedAt: now.addingTimeInterval(1),
                                    expiry: expiry, profileReadAt: nil, issue: nil)
        precondition(project(future).state == .notChecked)
        precondition(project(future).expiry == .notReported)
        for (issue, state) in [(E.Issue.unresolvedRenewal, E.State.outcomeUnknown),
                               (.userAttention, .needsAttention), (.otherNotice, .notChecked)] {
            let item = E.Observation(reportedAt: earlier, expiry: expiry,
                                     profileReadAt: earlier, issue: issue)
            precondition(project(item).state == state)
        }
        print("Activity evidence fixture checks passed")
    }
}
