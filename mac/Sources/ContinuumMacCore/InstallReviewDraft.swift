import Foundation

// A user-facing review draft, not a signed plan or device authorization.
// Presence rows are deliberately not promoted into a TransportBinding.
public struct InstallReviewDraft: Sendable {
    public enum Action: String, CaseIterable, Hashable, Sendable { case install, refresh }
    public enum Route: String, CaseIterable, Hashable, Sendable { case usb, wireless }

    public private(set) var candidate: PackageEvidence?
    public private(set) var action: Action = .install
    public private(set) var route: Route = .usb
    public private(set) var presence: [USBMuxPresence] = []
    public private(set) var selectedReference: String?

    public init() {}

    public mutating func selectCandidate(_ evidence: PackageEvidence?) { candidate = evidence }
    public mutating func selectAction(_ value: Action) { action = value }
    public mutating func selectRoute(_ value: Route) {
        if route != value { selectedReference = nil }
        route = value
    }

    public mutating func replacePresence(_ rows: [USBMuxPresence]) {
        presence = rows
        // Each explicit rescan requires another device choice. Never silently
        // reuse a stale row/device when the set of routes may have changed.
        selectedReference = nil
    }

    public var choices: [USBMuxPresence] {
        presence.filter { row in
            let count = route == .usb ? row.usbCount : row.wirelessCount
            return count == 1 && presence.filter { $0.reference == row.reference }.count == 1
        }
    }

    public mutating func selectDevice(_ reference: String?) {
        guard let reference, choices.contains(where: { $0.reference == reference }) else {
            selectedReference = nil
            return
        }
        selectedReference = reference
    }

    public var canReviewLocalSelection: Bool { candidate != nil && selectedReference != nil }
    // Never enable a real action from an unqualified host presence observation.
    public var liveActionsEnabled: Bool { false }
}
