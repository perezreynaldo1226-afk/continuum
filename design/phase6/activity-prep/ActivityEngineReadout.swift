import Foundation

// Compile against the real ContinuumRenewalReport and ActivityEvidence.
// Only reads values already produced by the engine.
struct ActivityEngineReadout {
    enum Maintenance: Equatable {
        case unavailable, idle, reserved, unresolved
    }

    let evidence: ActivityEvidence
    let managerRecordCount: Int
    let noticeCount: Int
    let maintenance: Maintenance

    static func make(report: ContinuumRenewalReport?, maintenance: Maintenance,
                     working: Bool, problemReported: Bool, now: Date) -> Self {
        let report = report.flatMap { value -> ContinuumRenewalReport? in
            guard value.schema == 1, value.finishedAt <= now,
                  value.apps.count <= ContinuumRenewalReport.maxApps,
                  Set(value.apps.map(\.id)).count == value.apps.count else { return nil }
            return value
        }
        let managers = report?.apps.filter(\.isManager) ?? []
        // Only the unique manager record can describe the host. Native signed
        // app records must not stand in for the profile of the running host.
        let manager = managers.count == 1 ? managers.first : nil
        let notices = (report?.items.map(\.notice) ?? []) + (report?.apps.compactMap(\.held) ?? [])
        let issues = notices.map(issue)
        let strongest: ActivityEvidence.Issue?
        if issues.contains(.unresolvedRenewal) {
            strongest = .unresolvedRenewal
        } else if issues.contains(.userAttention) {
            strongest = .userAttention
        } else if !issues.isEmpty || problemReported || maintenance == .unavailable || managers.count != 1 {
            strongest = .otherNotice
        } else {
            strongest = nil
        }

        let observation = report.map {
            ActivityEvidence.Observation(reportedAt: $0.finishedAt, expiry: manager?.expiry,
                                         profileReadAt: manager?.readAt, issue: strongest)
        }
        return Self(evidence: ActivityEvidence.project(
            observation: observation, working: working || maintenance == .reserved,
            unresolved: maintenance == .unresolved, now: now, staleAfter: 86_400),
            managerRecordCount: managers.count, noticeCount: notices.count, maintenance: maintenance)
    }

    // Exhaustive: adding a new engine notice forces a decision at compile time.
    static func issue(_ notice: ContinuumRenewalReport.Notice) -> ActivityEvidence.Issue {
        switch notice {
        case .checkLastRenewal, .unverified:
            return .unresolvedRenewal
        case .pairAgain, .signInAgain, .closeApps, .checkClock, .newCertificate,
             .needsAppIDs, .unknownExpiry, .unreadableChoice, .networkSignIn, .deviceConnection:
            return .userAttention
        case .offline, .cellular, .busy, .failed:
            return .otherNotice
        }
    }
}
