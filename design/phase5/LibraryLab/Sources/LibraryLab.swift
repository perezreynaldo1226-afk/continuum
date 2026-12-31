// Continuum Library lab: a design study with pretend apps only. Nothing here signs, installs, launches, reads an account,
// pairs, or uses the network. Every "open" is simulated and says so.
//
// Launch arguments choose the state (see README.md): -variant quiet|rail|thumb  -shared ready|expired|unknown
// -own ready|expired|unknown  -apps 0|12|100  -failure group|each  -query TEXT  -sheet none|blocked|menu|status

import SwiftUI

// MARK: - The state of the study

enum Variant: String { case quiet, rail, thumb }
enum Health: String { case ready, expired, unknown }
enum FailureStyle: String { case group, each }       // One banner and quiet dimming, or a mark on every affected app.

struct LabApp: Identifiable, Hashable {
    let id: Int
    let name: String
    let symbol: String
    let hue: Double
    let signedOnItsOwn: Bool             // In the menu only: never shown as a badge while it opens.
}

final class Lab: ObservableObject {
    let variant: Variant
    let failure: FailureStyle
    @Published var shared: Health
    @Published var own: Health
    @Published var apps: [LabApp]
    @Published var pinned: [Int]
    @Published var asList = false
    @Published var shelf = false         // Pinned apps on a shelf (Settings › Library & Appearance › Shelf).
    @Published var showNames = true      // Names under icons; VoiceOver still reads every name.
    @Published var query: String
    @Published var said = ""
    @Published var blocked: LabApp?
    @Published var showStatus: Bool
    let started = Date()
    /// Set by the combined prototype to go to Activity; standalone, the lab only says where recovery would be.
    var recover: (() -> Void)?

    func showRecovery() {
        if let recover { recover() } else { said = "Recovery in Activity (not part of this study)." }
    }

    init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        func value(_ key: String, _ fallback: String) -> String {
            guard let i = arguments.firstIndex(of: "-" + key), i + 1 < arguments.count else { return fallback }
            return arguments[i + 1]
        }
        variant = Variant(rawValue: value("variant", "thumb")) ?? .thumb
        failure = FailureStyle(rawValue: value("failure", "group")) ?? .group
        shared = Health(rawValue: value("shared", "ready")) ?? .ready
        own = Health(rawValue: value("own", "ready")) ?? .ready
        query = value("query", "")
        let count = Int(value("apps", "12")) ?? 12
        let made = Lab.fixture(count)
        apps = made
        pinned = Array(made.prefix(4).map(\.id))
        blocked = value("sheet", "none") == "blocked" ? made.first : nil
        showStatus = value("sheet", "none") == "status"
    }

    static let seed: [(String, String, Double)] = [
        ("Atlas", "globe", 0.58), ("Notebook", "note.text", 0.11), ("Orbit", "circle.circle", 0.74), ("Reader", "book", 0.47),
        ("Studio", "music.note", 0.93), ("Lens", "camera", 0.05), ("Arcade", "gamecontroller", 0.64), ("Terminal", "terminal", 0.60),
        ("Archive", "archivebox", 0.28), ("Wave", "waveform", 0.55), ("Canvas", "paintbrush", 0.80),
        ("A very long app name to check wrapping", "textformat", 0.50)]

    static func fixture(_ count: Int) -> [LabApp] {
        (0..<count).map { i in
            let s = seed[i % seed.count]
            return LabApp(id: i, name: i < seed.count ? s.0 : "\(s.0) \(i + 1)", symbol: s.1, hue: s.2, signedOnItsOwn: i == 7)
        }
    }

    func health(_ app: LabApp) -> Health { app.signedOnItsOwn ? own : shared }

    var segments: [ThreadSegment] {
        func r(_ h: Health) -> ThreadReadiness { h == .ready ? .ready : h == .expired ? .expired : .unknown }
        let inside = apps.filter { !$0.signedOnItsOwn }.count
        return [ThreadSegment(id: "shared", name: "Shared signature", apps: inside, readiness: r(shared))]
            + apps.filter(\.signedOnItsOwn).map { ThreadSegment(id: "own-\($0.id)", name: $0.name, apps: 1, readiness: r(own)) }
    }

    var counts: (expired: Int, unknown: Int, open: Int) {
        var c = (expired: 0, unknown: 0, open: 0)
        for a in apps {
            switch health(a) { case .expired: c.expired += 1; case .unknown: c.unknown += 1; case .ready: c.open += 1 }
        }
        return c
    }

    func matches(_ text: String) -> [LabApp] {
        let q = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        // Ranked: a name that starts with it first, then a word that starts with it, then anywhere. Stable within each.
        func rank(_ a: LabApp) -> Int {
            let n = a.name.lowercased()
            if n.hasPrefix(q) { return 0 }
            if n.split(separator: " ").contains(where: { $0.hasPrefix(q) }) { return 1 }
            return n.contains(q) ? 2 : 3
        }
        return apps.filter { rank($0) < 3 }.sorted { (rank($0), $0.id) < (rank($1), $1.id) }
    }

    func open(_ app: LabApp) {
        if health(app) == .ready {
            said = "Opened \(app.name) (simulated: nothing really opened)"
        } else {
            blocked = app
        }
    }

    func togglePin(_ app: LabApp, limit: Int) {
        if let i = pinned.firstIndex(of: app.id) { pinned.remove(at: i) }
        else if pinned.count < limit { pinned.append(app.id) }
    }
}

// MARK: - Library

struct LibraryScreen: View {
    @EnvironmentObject var lab: Lab
    @Environment(\.horizontalSizeClass) private var size
    @Environment(\.dynamicTypeSize) private var type
    @State private var appeared = false

    /// Pins depend on the width class only, never on text size, so a pin never moves out of Pinned.
    var pinLimit: Int { size == .regular ? 8 : 4 }

    var columns: Int {
        let base = size == .regular ? 8 : 4
        return type.isAccessibilitySize ? max(2, base / 2) : base
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Library").font(.system(.largeTitle, design: .rounded).weight(.bold))
                                .accessibilityAddTraits(.isHeader)
                            Spacer()
                            Options()
                        }
                        if !lab.apps.isEmpty { ContinuumThread(lab.segments).accessibilityHidden(true) }   // Said by the line below.
                    }
                    StatusLine()
                    if lab.apps.isEmpty {
                        ContentUnavailableView("No apps yet", systemImage: "square.grid.2x2",
                                               description: Text("Apps you add from Discover appear here."))
                            .padding(.top, 40)
                    } else if lab.variant != .thumb && !lab.query.isEmpty {
                        Section("Results", lab.matches(lab.query), columns: columns)
                    } else {
                        let pins = lab.pinned.prefix(pinLimit).compactMap { id in lab.apps.first { $0.id == id } }
                        if !pins.isEmpty { Section("Pinned", pins, columns: columns) }
                        Section("Other apps", lab.apps.filter { !lab.pinned.prefix(pinLimit).contains($0.id) }, columns: columns)
                    }
                }
                .padding(.horizontal, ContinuumLayout.screenInset)
                .padding(.top, ContinuumLayout.screenInset)
                .padding(.bottom, lab.variant == .thumb ? 90 : 24)
            }
            .toolbar(lab.variant == .thumb ? .hidden : .visible, for: .navigationBar)
            .modifier(TopSearch(enabled: lab.variant != .thumb))
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    if !lab.said.isEmpty {
                        Text(lab.said).font(.footnote).foregroundStyle(.secondary).padding(8)
                            .frame(maxWidth: .infinity).background(.bar)
                    }
                    if lab.variant == .thumb { ThumbSearch(columns: columns) }
                }
            }
            .sensoryFeedback(.selection, trigger: lab.pinned)
            .sheet(item: $lab.blocked) { app in Blocked(app: app).continuumSheetHeight() }
            .sheet(isPresented: $lab.showStatus) { StatusDetail().continuumSheetHeight() }
            .onAppear {
                guard !appeared else { return }
                appeared = true
                print(String(format: "LAB first-appear %.0f ms after the model was made", Date().timeIntervalSince(lab.started) * 1000))
            }
        }
    }

    @ViewBuilder func Section(_ title: String, _ apps: [LabApp], columns: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if lab.asList {
                LazyVStack(spacing: 0) { ForEach(apps) { Row(app: $0); Divider().padding(.leading, 64) } }
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: columns),
                          spacing: 16) { ForEach(apps) { Tile(app: $0, limit: pinLimit) } }
                    .padding(lab.shelf && title == "Pinned" ? 12 : 0)
                    .background {
                        if lab.shelf && title == "Pinned" {
                            ContinuumShape.rounded(20).fill(Color.accentColor.opacity(0.08))
                        }
                    }
            }
        }
    }
}

struct Options: View {
    @EnvironmentObject var lab: Lab
    var body: some View {
        Menu {
            Button(lab.asList ? "Show as Grid" : "Show as List",
                   systemImage: lab.asList ? "square.grid.2x2" : "list.bullet") { lab.asList.toggle() }
            Button("About the Library", systemImage: "info.circle") { lab.said = "About: one tap opens an app (simulated)." }
        } label: {
            Image(systemName: "ellipsis").font(.body.weight(.semibold)).frame(width: 44, height: 44)
                .background(Circle().fill(Color(.secondarySystemBackground)))
        }
        .accessibilityLabel("Library options")
    }
}

struct TopSearch: ViewModifier {
    @EnvironmentObject var lab: Lab
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled { content.searchable(text: $lab.query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find an app") } else { content }
    }
}

// MARK: - Status: one line when healthy, one banner when something needs doing

struct StatusLine: View {
    @EnvironmentObject var lab: Lab

    var body: some View {
        let c = lab.counts
        if c.expired == 0 && c.unknown == 0 {
            Button { lab.showStatus = true } label: {
                HStack(spacing: 6) {
                    Text(ContinuumThread.summary(lab.segments) + " · renews in 4 days").foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .font(.subheadline)
                .continuumTouchArea(vertical: 13.5)
            }
            .buttonStyle(.plain)
            .continuumKeepLayout(vertical: 13.5)
            .accessibilityLabel(ContinuumThread.summary(lab.segments) + ", renews in 4 days. Details")
        } else {
            let single = c.expired + c.unknown == 1 ? lab.apps.first { lab.health($0) != .ready } : nil
            let tint: Color = c.expired > 0 ? .continuumRenewal : .gray
            let still = c.open == 0 ? library("No app has a ready signature")
                : single != nil ? library("Your other \(c.open) apps aren't affected") : library("\(c.open) apps aren't affected")
            let words = [c.expired > 0 && c.unknown > 0 ? library("\(c.unknown) apps can't be checked") : nil, still]
                .compactMap { $0 }.joined(separator: " · ")
            VStack(alignment: .leading, spacing: 8) {
                Label(single.map { c.expired > 0 ? library("\($0.name) needs renewal") : library("\($0.name) can't be checked") }
                          ?? (c.expired > 0 ? library("\(c.expired) apps need renewal") : library("\(c.unknown) apps can't be checked")),
                      systemImage: c.expired > 0 ? "clock.badge.exclamationmark" : "questionmark.circle")
                    .font(.subheadline.weight(.semibold))
                Text(words).font(.footnote).foregroundStyle(.secondary)
                Button("Show Recovery") { lab.showRecovery() }
                    .buttonStyle(.borderedProminent).controlSize(.small)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ContinuumShape.rounded(14).fill(tint.opacity(0.12)))
            .overlay(ContinuumShape.rounded(14).strokeBorder(tint.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: c.expired > 0 ? [] : [4, 3])))
            .accessibilityElement(children: .contain)
        }
    }

}

/// The Library's counted and composed sentences, from Library.xcstrings: whole sentences with native plural forms,
/// never words glued together, so another language can order and inflect them its own way.
func library(_ key: String.LocalizationValue) -> String { String(localized: key, table: "Library") }

struct Rail: View {
    var body: some View {
        GeometryReader { g in
            Capsule().fill(.quaternary).overlay(alignment: .leading) { Capsule().fill(.green).frame(width: g.size.width * 4 / 7) }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }
}

struct StatusDetail: View {
    @EnvironmentObject var lab: Lab
    var body: some View {
        NavigationStack {
            List {
                LabeledContent("Apps inside Continuum", value: word(lab.shared))
                LabeledContent("Apps signed on their own", value: word(lab.own))
                Text("Simulated status. Nothing is checked or renewed in this study.").font(.footnote).foregroundStyle(.secondary)
            }
            .navigationTitle("Signing")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
    func word(_ h: Health) -> String { h == .ready ? "Signed · 4 days" : h == .expired ? "Needs renewal" : "Can't be checked" }
}

// MARK: - An app

struct Icon: View {
    let app: LabApp
    var side: CGFloat = 60
    var body: some View {
        ContinuumShape.icon(side: side)
            .fill(LinearGradient(colors: [Color(hue: app.hue, saturation: 0.55, brightness: 0.92),
                                          Color(hue: app.hue, saturation: 0.75, brightness: 0.70)],
                                 startPoint: .top, endPoint: .bottom))
            .overlay(Image(systemName: app.symbol).font(.system(size: side * 0.42, weight: .medium)).foregroundStyle(.white))
            .continuumPressedDim(ContinuumShape.icon(side: side))
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

/// How an app's state shows: nothing while it opens. Expired: dimmed; unknown: dimmed less, with a dashed outline so it
/// doesn't look like a confirmed expiry. With FailureStyle.each, also a small mark beside the artwork (never on it).
struct StateLook: ViewModifier {
    @EnvironmentObject var lab: Lab
    let app: LabApp
    let side: CGFloat
    func body(content: Content) -> some View {
        let h = lab.health(app)
        let minority = h != lab.shared || lab.failure == .each    // An app that differs from its group is always marked.
        content
            .saturation(h == .ready ? 1 : 0.25)
            .opacity(h == .ready ? 1 : h == .expired ? 0.7 : 0.8)
            .overlay {
                if h == .unknown {
                    ContinuumShape.icon(side: side)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])).foregroundStyle(.secondary)
                }
            }
            .overlay(alignment: .topTrailing) {
                if h != .ready && minority {
                    Image(systemName: h == .expired ? "clock.fill" : "questionmark")
                        .font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(h == .expired ? Color.continuumRenewal : Color.gray))
                        .overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 2))
                        .offset(x: 7, y: -7)
                }
            }
    }
}

struct Tile: View {
    @EnvironmentObject var lab: Lab
    let app: LabApp
    let limit: Int
    var body: some View {
        Button { lab.open(app) } label: {
            VStack(spacing: 6) {
                Icon(app: app).modifier(StateLook(app: app, side: 60))
                if lab.showNames {
                    Text(app.name).font(.caption).lineLimit(2).multilineTextAlignment(.center)
                        .foregroundStyle(.primary)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(ContinuumPressStyle())
        .modifier(AppActions(app: app, limit: limit))
    }
}

struct Row: View {
    @EnvironmentObject var lab: Lab
    let app: LabApp
    var body: some View {
        Button { lab.open(app) } label: {
            HStack(spacing: 12) {
                Icon(app: app, side: 44).modifier(StateLook(app: app, side: 44))
                Text(app.name).lineLimit(1).foregroundStyle(.primary)
                Spacer()
                if lab.health(app) != .ready {
                    Text(lab.health(app) == .expired ? "Needs renewal" : "Can't be checked").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(ContinuumPressStyle())
        .modifier(AppActions(app: app, limit: 4))
    }
}

/// Long-press menu, and the same actions for VoiceOver. Its default action stays Open.
struct AppActions: ViewModifier {
    @EnvironmentObject var lab: Lab
    let app: LabApp
    let limit: Int
    func body(content: Content) -> some View {
        let pinned = lab.pinned.contains(app.id)
        let h = lab.health(app)
        content
            .contextMenu {
                Section(app.signedOnItsOwn ? "Keeps working on its own · \(word(h))" : "Works with Continuum · \(word(h))") {
                    Button(pinned ? "Unpin" : (lab.pinned.count < limit ? "Pin" : "Replace a Pin…"),
                           systemImage: pinned ? "pin.slash" : "pin") { lab.togglePin(app, limit: limit) }
                    Button("Info", systemImage: "info.circle") { lab.said = "Info for \(app.name) (simulated)." }
                    Button("Share", systemImage: "square.and.arrow.up") { lab.said = "Share \(app.name) (simulated)." }
                    Button("Open with Options", systemImage: "slider.horizontal.3") { lab.said = "Options for \(app.name) (simulated)." }
                }
                Button("Remove App…", systemImage: "trash", role: .destructive) { lab.said = "Remove \(app.name) (simulated: nothing removed)." }
            } preview: {
                VStack(spacing: 8) { Icon(app: app, side: 84); Text(app.name).font(.headline) }.padding(24)
            }
            .accessibilityLabel(app.name + (h == .ready ? "" : h == .expired ? ", needs renewal" : ", status can't be checked"))
            .accessibilityHint(h == .ready ? "Opens the app" : "Explains what to do")
            .accessibilityAction(named: pinned ? "Unpin" : "Pin") { lab.togglePin(app, limit: limit) }
            .accessibilityAction(named: "Info") { lab.said = "Info for \(app.name) (simulated)." }
            .accessibilityAction(named: "Share") { lab.said = "Share \(app.name) (simulated)." }
    }
    func word(_ h: Health) -> String { h == .ready ? "opens" : h == .expired ? "needs renewal" : "can't be checked" }
}

struct Blocked: View {
    @EnvironmentObject var lab: Lab
    let app: LabApp
    var details: some View {
        Button { lab.blocked = nil; lab.showStatus = true } label: { Text("View Details").continuumTouchArea(vertical: 13) }
            .continuumKeepLayout(vertical: 13)
    }
    var close: some View {
        Button { lab.blocked = nil } label: { Text("Close").continuumTouchArea(horizontal: 2, vertical: 13) }
            .continuumKeepLayout(horizontal: 2, vertical: 13)
    }
    var body: some View {
        let h = lab.health(app)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Icon(app: app, side: 48)
                VStack(alignment: .leading) {
                    Text(app.name).font(.headline)
                    Text(h == .expired ? "Needs renewal before it opens" : "Its status can't be checked right now")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            let others = lab.apps.filter { !$0.signedOnItsOwn }.count - 1
            Text(app.signedOnItsOwn ? "This app keeps its own signature. Your other apps aren't affected."
                 : others == 0 ? library("This app works through Continuum's signature.")
                 : library("This app works through Continuum's signature, like \(others) other apps here."))
                .font(.callout)
            Button { lab.blocked = nil; lab.showRecovery() } label: {
                Text("Show Recovery").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).controlSize(.large)
            ViewThatFits(in: .horizontal) {
                HStack { details; Spacer(); close }
                VStack(alignment: .leading, spacing: 0) { details; close }
            }
            Text("Simulated. Nothing is renewed in this study.").font(.footnote).foregroundStyle(.secondary)
        }
        .padding(24)
        .continuumFitsOrScrolls()
    }
}

// MARK: - Search at the thumb: the field at the bottom, results stacked upward from it, nearest match closest

struct ThumbSearch: View {
    @EnvironmentObject var lab: Lab
    @FocusState private var focused: Bool
    let columns: Int
    var body: some View {
        let found = lab.matches(lab.query)
        VStack(spacing: 0) {
            if !lab.query.isEmpty {
                VStack(spacing: 0) {
                    if found.count > 5 {
                        Text(library("\(found.count - 5) more: keep typing")).font(.footnote).foregroundStyle(.secondary).padding(.vertical, 6)
                    }
                    if found.isEmpty { Text("No app matches").font(.footnote).foregroundStyle(.secondary).padding(.vertical, 10) }
                    ForEach(found.prefix(5).reversed()) { app in        // The best match ends up nearest the field.
                        Row(app: app).padding(.horizontal, 16)
                    }
                }
                .background(.regularMaterial)
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find an app", text: $lab.query)
                    .focused($focused)
                    .submitLabel(.go)
                    .onSubmit { if found.count == 1 { lab.open(found[0]) } else if found.count > 1 { lab.said = library("\(found.count) apps match: choose one.") } }
                if !lab.query.isEmpty {
                    Button { lab.query = "" } label: { Image(systemName: "xmark.circle.fill").continuumTouchArea(horizontal: 12.5, vertical: 12.5) }
                        .continuumKeepLayout(horizontal: 12.5, vertical: 12.5)
                        .foregroundStyle(.secondary).accessibilityLabel("Clear")
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            .background(Capsule().fill(Color(.secondarySystemBackground)))
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(.bar)
        }
    }
}
