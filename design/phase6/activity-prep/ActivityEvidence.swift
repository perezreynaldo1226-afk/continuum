import Foundation

// Phase 6 Batch 2 preparation. Pure presentation logic; not a renewal authority.
// No I/O, signing, credentials, scheduling, retry or mutation APIs.
struct ActivityEvidence: Equatable {
    enum Issue: Equatable {
        case unresolvedRenewal, userAttention, otherNotice
    }
    enum State: Equatable {
        case outcomeUnknown, inProgress, needsAttention, notChecked, recorded
    }
    enum Expiry: Equatable {
        case notReported
        case storeRecord(Date)
        case deviceObservation(expiry: Date, observedAt: Date)
    }
    struct Observation: Equatable {
        let reportedAt: Date
        let expiry: Date?
        let profileReadAt: Date?
        let issue: Issue?
    }
    let state: State
    let expiry: Expiry
    let reportedAt: Date?
    let lastReportIsStale: Bool

    // 'working' is the existing engine's transient state, not a persisted
    // pending-request indicator. The bridge must also supply unresolved.
    static func project(
        observation: Observation?, working: Bool, unresolved: Bool,
        now: Date, staleAfter: TimeInterval
    ) -> Self {
        let valid = observation.flatMap { value -> Observation? in
            guard value.reportedAt <= now else { return nil }
            return value
        }
        let stale = valid.map { now.timeIntervalSince($0.reportedAt) > staleAfter } ?? false
        let expiry: Expiry
        if let value = valid, let date = value.expiry {
            if let read = value.profileReadAt, read <= value.reportedAt {
                expiry = .deviceObservation(expiry: date, observedAt: read)
            } else {
                expiry = .storeRecord(date)
            }
        } else {
            expiry = .notReported
        }

        let state: State
        if unresolved || valid?.issue == .unresolvedRenewal {
            state = .outcomeUnknown
        } else if working {
            state = .inProgress
        } else if valid?.issue == .userAttention {
            state = .needsAttention
        } else if valid == nil || stale || valid?.issue == .otherNotice {
            state = .notChecked
        } else {
            state = .recorded
        }
        return Self(state: state, expiry: expiry, reportedAt: valid?.reportedAt,
                    lastReportIsStale: stale)
    }
}
