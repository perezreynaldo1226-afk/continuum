// The one fictional world every tab shows (Phase 5, #65). Pretend data only: nothing here reads a device, an account,
// a certificate, a file or the network. Every tab should take its facts from here so the tabs agree with each other.

import SwiftUI

/// The tabs, in order.
enum ContinuumTab: String, Hashable, CaseIterable {
    case library, discover, activity, ecosystem, settings
}

/// A state of the whole world. Raw values match ActivityFixture's, so one launch argument drives every tab:
/// -fixture "Healthy" | "Shared expired" | "One app expired" | "Status unknown" | "Outcome unclear"
enum WorldScenario: String, CaseIterable, Identifiable {
    case healthy = "Healthy", sharedExpired = "Shared expired", ownExpired = "One app expired"
    case unknown = "Status unknown", uncertain = "Outcome unclear"
    var id: String { rawValue }
}

/// Where a cross-tab link should land. The receiving tab reads `world.focus`, shows it, then calls `world.settle()`.
enum WorldFocus: Equatable {
    case signingGroup(String)      // Activity: explain this group's signature and its recovery.
    case macRecovery               // Ecosystem: the Mac-assisted recovery proposal.
    case appIcon                   // Settings: Library & Appearance › App Icon.
}

struct WorldSource: Identifiable, Hashable {
    let id: String
    let name: String
    let host: String               // Fictional; .example only.
}

struct WorldApp: Identifiable, Hashable {
    let id: String
    let name: String
    let symbol: String
    let hue: Double
    let sourceID: String?          // nil: added by hand, not from a source.
    let installed: String?         // Installed version; nil: available in Discover, not installed.
    let latest: String             // Latest version its source lists.
    let group: String              // Signing group id.
    var hasUpdate: Bool { installed != nil && installed != latest }
}

struct WorldGroup: Identifiable, Hashable {
    enum Readiness { case ready, expired, unknown }
    let id: String
    let title: String
    let readiness: Readiness
    let unconfirmed: Bool          // A renewal was sent and its outcome isn't known yet.
}

struct WorldCertificate {
    let kind = "Development · free account"
    let validUntil = "4 Jan, 10:12"
    let renewsIn = "4 days"
    let appIDsUsed = 3, appIDLimit = 10
}

final class ContinuumWorld: ObservableObject {
    @Published var scenario: WorldScenario { didSet { onChange?() } }
    @Published var tab: ContinuumTab = .library
    @Published var focus: WorldFocus?
    let certificate = WorldCertificate()
    var onChange: (() -> Void)?

    init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        func value(_ k: String) -> String? {
            guard let i = arguments.firstIndex(of: k), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        scenario = value("-fixture").flatMap(WorldScenario.init(rawValue:)) ?? .healthy
        tab = value("-tab").flatMap(ContinuumTab.init(rawValue:)) ?? .library
    }

    static let sharedGroup = "shared", ownGroup = "terminal"

    let sources: [WorldSource] = [
        .init(id: "field", name: "Field Notes", host: "fieldnotes.example"),
        .init(id: "open", name: "Open Studio", host: "openstudio.example"),
        .init(id: "orbit", name: "Orbit Labs", host: "orbitlabs.example"),
        .init(id: "pocket", name: "Pocket Tools", host: "pockettools.example"),
    ]

    /// Twelve installed apps (eleven share Continuum's signature, Terminal keeps its own) and one new listing.
    let apps: [WorldApp] = {
        let s = ContinuumWorld.sharedGroup
        return [
            .init(id: "atlas", name: "Atlas", symbol: "globe", hue: 0.58, sourceID: "field", installed: "2.1", latest: "2.1", group: s),
            .init(id: "notebook", name: "Notebook", symbol: "note.text", hue: 0.11, sourceID: nil, installed: "1.0", latest: "1.0", group: s),
            .init(id: "orbit", name: "Orbit", symbol: "circle.circle", hue: 0.74, sourceID: "orbit", installed: "1.8", latest: "1.8", group: s),
            .init(id: "reader", name: "Reader", symbol: "book", hue: 0.47, sourceID: "field", installed: "3.0", latest: "3.0", group: s),
            .init(id: "studio", name: "Studio", symbol: "music.note", hue: 0.93, sourceID: "open", installed: "1.4", latest: "1.5", group: s),
            .init(id: "lens", name: "Lens", symbol: "camera", hue: 0.05, sourceID: "open", installed: "1.2", latest: "1.2", group: s),
            .init(id: "arcade", name: "Arcade", symbol: "gamecontroller", hue: 0.64, sourceID: "pocket", installed: "2.0", latest: "2.0", group: s),
            .init(id: "terminal", name: "Terminal", symbol: "terminal", hue: 0.60, sourceID: "pocket", installed: "0.9", latest: "0.9", group: ContinuumWorld.ownGroup),
            .init(id: "archive", name: "Archive", symbol: "archivebox", hue: 0.28, sourceID: "pocket", installed: "1.1", latest: "1.1", group: s),
            .init(id: "wave", name: "Wave", symbol: "waveform", hue: 0.55, sourceID: "orbit", installed: "4.2", latest: "4.2", group: s),
            .init(id: "canvas", name: "Canvas", symbol: "paintbrush", hue: 0.80, sourceID: "open", installed: "1.0", latest: "1.0", group: s),
            .init(id: "postcard", name: "Postcard", symbol: "envelope", hue: 0.36, sourceID: "field", installed: "1.3", latest: "1.3", group: s),
            .init(id: "compass", name: "Compass", symbol: "location.north", hue: 0.15, sourceID: "field", installed: nil, latest: "1.0", group: s),
        ]
    }()

    var installed: [WorldApp] { apps.filter { $0.installed != nil } }
    func source(_ app: WorldApp) -> WorldSource? { sources.first { $0.id == app.sourceID } }

    var groups: [WorldGroup] {
        let shared: WorldGroup.Readiness = scenario == .sharedExpired ? .expired : (scenario == .unknown || scenario == .uncertain) ? .unknown : .ready
        return [
            WorldGroup(id: Self.sharedGroup, title: "Apps inside Continuum", readiness: shared, unconfirmed: scenario == .uncertain),
            WorldGroup(id: Self.ownGroup, title: "Terminal", readiness: scenario == .ownExpired ? .expired : .ready, unconfirmed: false),
        ]
    }
    func group(_ id: String) -> WorldGroup? { groups.first { $0.id == id } }
    func apps(in group: String) -> [WorldApp] { installed.filter { $0.group == group } }

    /// What the Thread draws: segment widths follow app counts, never time.
    var segments: [ThreadSegment] {
        groups.map { g in
            ThreadSegment(id: g.id, name: g.title, apps: apps(in: g.id).count,
                          readiness: g.readiness == .ready ? .ready : g.readiness == .expired ? .expired : .unknown,
                          unconfirmed: g.unconfirmed)
        }
    }
    /// Groups needing attention: the Activity tab's badge.
    var attention: Int { groups.filter { $0.readiness != .ready || $0.unconfirmed }.count }

    /// Go to a tab, optionally to one thing on it.
    func show(_ focus: WorldFocus) {
        self.focus = focus
        switch focus {
        case .signingGroup: tab = .activity
        case .macRecovery: tab = .ecosystem
        case .appIcon: tab = .settings
        }
    }
    func settle() { focus = nil }
}
