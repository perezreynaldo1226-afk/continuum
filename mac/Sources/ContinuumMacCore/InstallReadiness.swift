// A planning model, not an installer. All facts start unknown.
// No operation can be authorized by this model alone.
public enum Evidence: Equatable, Sendable {
    case unknown, confirmed, failed
}

public enum InstallKind: Sendable {
    case fresh, update
}

public enum Requirement: String, CaseIterable, Sendable {
    case package, device, pairing, certificate, provisioningProfile, backup
}

public struct InstallReadiness: Sendable {
    public let kind: InstallKind
    public private(set) var evidence: [Requirement: Evidence] = [:]

    public init(kind: InstallKind) { self.kind = kind }

    public mutating func record(_ fact: Evidence, for requirement: Requirement) {
        evidence[requirement] = fact
    }

    public var outstanding: [Requirement] {
        Requirement.allCases.filter { requirement in
            if requirement == .backup, case .fresh = kind { return false }
            return evidence[requirement] != .confirmed
        }
    }

    // This indicates eligibility for a separate review, not consent to install.
    public var readyForReview: Bool { outstanding.isEmpty }
}
