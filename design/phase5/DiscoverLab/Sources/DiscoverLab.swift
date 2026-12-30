// Continuum Discover lab: Claude's alternative Discovery concept and source management (Phase 5.2, #65).
// Simulator-only design study with fictional sources and apps. It fetches, adds, shares, downloads, signs and installs
// nothing: every action is simulated and says so.
//
// Launch arguments: -screen browse|sources|add|empty|refused|changed   -query TEXT

import SwiftUI

// MARK: - Fixtures

struct Source: Identifiable, Hashable {
    let id: String
    let name: String
    let host: String
    let apps: Int
    let checked: String         // When it was last read, as words.
    let problem: String?        // Why it couldn't be read last time, if it couldn't.
}

struct Listing: Identifiable, Hashable {
    let id: String
    let name: String
    let line: String
    let version: String
    let sources: [String]       // The same app from two sources is listed once.
    let symbol: String
    let hue: Double
    let added: Int              // Days since the source added this version.
    let installed: String?      // The version in the Library, if any.

    var update: Bool { installed != nil && installed != version }
}

enum Fixture {
    static let sources = [
        Source(id: "field", name: "Field Notes", host: "fieldnotes.example", apps: 6, checked: "Today", problem: nil),
        Source(id: "open", name: "Open Studio", host: "openstudio.example", apps: 9, checked: "Today", problem: nil),
        Source(id: "orbit", name: "Orbit Labs", host: "orbitlabs.example", apps: 3, checked: "3 days ago", problem: "Couldn't be reached"),
    ]
    static let apps = [
        Listing(id: "studio", name: "Studio", line: "A pocket creative workspace", version: "1.5", sources: ["open"], symbol: "scribble", hue: 0.80, added: 1, installed: "1.4"),
        Listing(id: "reader", name: "Reader", line: "A calmer reading experience", version: "3.0", sources: ["field"], symbol: "book", hue: 0.47, added: 30, installed: "3.0"),
        Listing(id: "atlas", name: "Atlas", line: "Keep your favourite places close", version: "2.1", sources: ["field", "orbit"], symbol: "globe.americas", hue: 0.58, added: 2, installed: nil),
        Listing(id: "tide", name: "Tide", line: "Plan around the water", version: "0.9", sources: ["open"], symbol: "water.waves", hue: 0.55, added: 4, installed: nil),
        Listing(id: "orbit", name: "Orbit", line: "Track small projects", version: "1.8", sources: ["orbit"], symbol: "circle.dotted.circle", hue: 0.74, added: 12, installed: nil),
        Listing(id: "lens", name: "Lens", line: "Make room for your photos", version: "1.2", sources: ["open"], symbol: "camera.aperture", hue: 0.05, added: 20, installed: nil),
        Listing(id: "quill", name: "Quill", line: "Write without the clutter", version: "4.2", sources: ["field"], symbol: "pencil.line", hue: 0.11, added: 45, installed: nil),
    ]
    static func source(_ id: String) -> Source? { sources.first { $0.id == id } }
}

final class Model: ObservableObject {
    @Published var sources: [Source]
    @Published var query: String
    @Published var showSources: Bool
    @Published var adding: Bool
    @Published var refused: Bool
    @Published var changed: Bool
    @Published var said = ""

    init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        func value(_ key: String, _ fallback: String) -> String {
            guard let i = arguments.firstIndex(of: "-" + key), i + 1 < arguments.count else { return fallback }
            return arguments[i + 1]
        }
        let screen = value("screen", "browse")
        sources = screen == "empty" ? [] : Fixture.sources
        query = value("query", "")
        showSources = screen == "sources" || screen == "add"
        adding = screen == "add"
        refused = screen == "refused"
        changed = screen == "changed"
    }

    var apps: [Listing] {
        let ids = Set(sources.map(\.id))
        return Fixture.apps.filter { !ids.isDisjoint(with: $0.sources) }
    }
}

// MARK: - App

@main
struct DiscoverLabApp: App {
    @StateObject private var model = Model()
    @State private var tab = 1
    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                Text("Library").tabItem { Label("Library", systemImage: "square.grid.2x2") }.tag(0)
                Discover().tabItem { Label("Discover", systemImage: "safari") }.tag(1)
                Text("Activity").tabItem { Label("Activity", systemImage: "waveform.path.ecg") }.tag(2)
                Text("Settings").tabItem { Label("Settings", systemImage: "gearshape") }.tag(3)
            }
            .environmentObject(model)
            .tint(Color(red: 0.05, green: 0.55, blue: 0.55))    // The one action colour, as in ContinuumThread.
        }
    }
}

// MARK: - Discover: what changed for you first, then what's new, then each source as a shelf

struct Discover: View {
    @EnvironmentObject var model: Model

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Discover").font(.system(.largeTitle, design: .rounded).weight(.bold)).accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button { model.showSources = true } label: {
                            Text(model.sources.isEmpty ? "Add Source" : sourcesWord).font(.subheadline.weight(.medium))
                        }
                    }
                    if model.sources.isEmpty {
                        Empty()
                    } else if !model.query.isEmpty {
                        Results()
                    } else {
                        let updates = model.apps.filter(\.update)
                        if !updates.isEmpty {
                            Shelf(title: updates.count == 1 ? "1 update for your apps" : "\(updates.count) updates for your apps") {
                                ForEach(updates) { Row(app: $0) }
                            }
                        }
                        let fresh = model.apps.filter { $0.added <= 7 && $0.installed == nil }.sorted { $0.added < $1.added }
                        if !fresh.isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("New this week").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 12) { ForEach(fresh) { Card(app: $0) } }
                                }
                                .scrollClipDisabled()
                            }
                        }
                        ForEach(model.sources) { source in
                            let here = model.apps.filter { $0.sources.first == source.id }
                            if !here.isEmpty {
                                Shelf(title: source.name, note: source.problem.map { "\($0) · showing what it listed \(source.checked.lowercased())" }) {
                                    ForEach(here.prefix(3)) { Row(app: $0) }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 90)
            }
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .bottom) { if !model.sources.isEmpty { SearchField() } }
            .sheet(isPresented: $model.showSources) { Sources() }
            .sheet(isPresented: $model.refused) { Refused() }
            .sheet(isPresented: $model.changed) { Changed() }
        }
    }

    var sourcesWord: String { model.sources.count == 1 ? "1 Source" : "\(model.sources.count) Sources" }
}

struct Shelf<Content: View>: View {
    let title: String
    var note: String? = nil
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if let note { Label(note, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.secondary) }
            }
            VStack(spacing: 0) { content }
        }
    }
}

struct Mark: View {
    let app: Listing
    var side: CGFloat = 56
    var body: some View {
        RoundedRectangle(cornerRadius: side * 0.225, style: .continuous)
            .fill(LinearGradient(colors: [Color(hue: app.hue, saturation: 0.55, brightness: 0.92), Color(hue: app.hue, saturation: 0.75, brightness: 0.68)],
                                 startPoint: .top, endPoint: .bottom))
            .overlay(Image(systemName: app.symbol).font(.system(size: side * 0.44, weight: .medium)).foregroundStyle(.white))
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

/// The one thing to do with an app, from the Library's point of view: open what you have, update it, or get it.
struct Action: View {
    @EnvironmentObject var model: Model
    let app: Listing
    var body: some View {
        let word = app.update ? "Update" : app.installed != nil ? "Open" : "Get"
        Button(word) { model.said = "\(word) \(app.name) (simulated: nothing happened)." }
            .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
            .fontWeight(.semibold)
            .accessibilityLabel("\(word) \(app.name)")
    }
}

struct Row: View {
    let app: Listing
    var body: some View {
        HStack(spacing: 12) {
            Mark(app: app, side: 52)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Action(app: app)
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
    var detail: String {
        if app.update, let v = app.installed { return "\(v) → \(app.version) · \(Fixture.source(app.sources[0])?.name ?? "")" }
        if app.installed != nil { return "In your Library · \(app.version)" }
        return app.line
    }
}

struct Card: View {
    let app: Listing
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Mark(app: app, side: 60)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.headline)
                Text(app.line).font(.subheadline).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true)
            }
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(origin).font(.caption.weight(.medium)).lineLimit(1)
                    Text(app.added == 1 ? "Yesterday" : "\(app.added) days ago").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Action(app: app)
            }
        }
        .padding(14)
        .frame(width: 220, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(hue: app.hue, saturation: 0.6, brightness: 0.7).opacity(0.12)))   // A tint over the system background, so it adapts to dark.
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.primary.opacity(0.06)))
        .accessibilityElement(children: .combine)
    }
    var origin: String {
        let names = app.sources.compactMap { Fixture.source($0)?.name }
        return names.count > 1 ? "\(names[0]) +\(names.count - 1)" : names.first ?? ""
    }
}

struct Results: View {
    @EnvironmentObject var model: Model
    var body: some View {
        let q = model.query.lowercased()
        let found = model.apps.filter { $0.name.lowercased().contains(q) || $0.line.lowercased().contains(q) }
        Shelf(title: found.isEmpty ? "No app matches" : "Results") { ForEach(found) { Row(app: $0) } }
    }
}

struct SearchField: View {
    @EnvironmentObject var model: Model
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find an app in your sources", text: $model.query).autocorrectionDisabled()
            if !model.query.isEmpty {
                Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .foregroundStyle(.secondary).accessibilityLabel("Clear")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(Capsule().fill(Color(.secondarySystemBackground)))
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(.bar)
    }
}

struct Empty: View {
    @EnvironmentObject var model: Model
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Apps come from sources you choose").font(.title3.weight(.semibold))
            Text("A source is a list of apps someone publishes. Add one from a link you trust, and its apps appear here. Adding a source installs nothing.")
                .foregroundStyle(.secondary)
            Button("Add a Source") { model.adding = true; model.showSources = true }.buttonStyle(.borderedProminent)
        }
        .padding(.top, 30)
    }
}

// MARK: - Sources: a quiet list, a preview before adding, sharing as a plain link

struct Sources: View {
    @EnvironmentObject var model: Model
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.sources) { s in
                        HStack(spacing: 12) {
                            Image(systemName: s.problem == nil ? "tray.full" : "exclamationmark.triangle")
                                .foregroundStyle(s.problem == nil ? Color.secondary : Color.orange).frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(s.name).font(.body.weight(.medium))
                                Text("\(s.host) · \(s.apps) apps").font(.footnote).foregroundStyle(.secondary)
                                Text(s.problem.map { "\($0) · last read \(s.checked.lowercased())" } ?? "Read \(s.checked.lowercased())")
                                    .font(.footnote).foregroundStyle(s.problem == nil ? Color.secondary : Color.orange)
                            }
                        }
                        .padding(.vertical, 2)
                        .contextMenu {
                            ShareLink(item: "https://\(s.host)/apps.json") { Label("Share Link", systemImage: "square.and.arrow.up") }
                            Button("Check Now", systemImage: "arrow.clockwise") { model.said = "Checked \(s.name) (simulated)." }
                            Button("Remove Source…", systemImage: "minus.circle", role: .destructive) { model.said = "Remove \(s.name) (simulated)." }
                        }
                        .swipeActions {
                            Button("Remove", role: .destructive) { model.said = "Remove \(s.name) (simulated)." }
                        }
                    }
                } footer: {
                    Text("Removing a source never removes apps you already have. They stay in your Library.")
                }
            }
            .navigationTitle("Sources")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { model.showSources = false } }
                ToolbarItem(placement: .topBarTrailing) { Button("Add", systemImage: "plus") { model.adding = true } }
            }
            .sheet(isPresented: $model.adding) { AddSource().presentationDetents([.large]) }
        }
    }
}

/// Paste or open a link, then see what it is before anything is added.
struct AddSource: View {
    @EnvironmentObject var model: Model
    @State private var link = "https://tidepool.example/apps.json"
    var body: some View {
        NavigationStack {
            Form {
                Section("Link") {
                    TextField("https://…", text: $link).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                Section {
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.teal.gradient)
                            .overlay(Image(systemName: "water.waves").foregroundStyle(.white)).frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Tidepool").font(.headline)
                            Text("tidepool.example").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    LabeledContent("Apps it lists", value: "4")
                    LabeledContent("Connection", value: "Secure (HTTPS)")
                    LabeledContent("Also in your sources", value: "1 app")
                } header: { Text("Preview") } footer: {
                    Text("Adding a source only shows its apps in Discover. Nothing is downloaded or installed until you choose an app and review it.")
                }
            }
            .navigationTitle("Add Source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.adding = false } }
                ToolbarItem(placement: .confirmationAction) { Button("Add") { model.adding = false; model.said = "Added Tidepool (simulated)." } }
            }
            .safeAreaInset(edge: .bottom) {
                Text("Simulated preview. Nothing was fetched.").font(.footnote).foregroundStyle(.secondary).padding()
            }
        }
    }
}

// MARK: - Refused and changed: plain words, no cryptography

/// A link that isn't secure is refused outright: there's no "add anyway".
struct Refused: View {
    @EnvironmentObject var model: Model
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: "lock.slash").font(.largeTitle).foregroundStyle(.orange)
                Text("This source can't be added").font(.title2.weight(.bold))
                Text("cheapapps.example sends its list over a connection that isn't secure, so anyone on the network could change which apps it offers.")
                Text("Continuum only adds sources that use a secure connection (https). If you trust whoever publishes it, ask them for a secure link.")
                    .foregroundStyle(.secondary)
                Spacer()
                Button { model.refused = false } label: { Text("OK").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                Text("Simulated. Nothing was fetched.").font(.footnote).foregroundStyle(.secondary)
            }
            .padding(24)
        }
    }
}

/// The source now says it is someone else. Updates from it pause; installed apps stay as they are.
struct Changed: View {
    @EnvironmentObject var model: Model
    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Updates from Open Studio are paused", systemImage: "pause.circle").font(.headline)
                        Text("Open Studio now describes itself differently from when you added it. Until you decide, Continuum won't install updates from it. Your apps from it stay in your Library and keep their data.")
                            .font(.subheadline)
                    }
                    .padding(.vertical, 4)
                }
                Section("What changed") {
                    LabeledContent("When you added it", value: "openstudio.example")
                    LabeledContent("Now", value: "studio-apps.example")
                    LabeledContent("Apps affected", value: "Studio, Lens")
                }
                Section {
                    Button("Keep Updates Paused") { model.changed = false }
                    Button("Trust the New Publisher…") { model.said = "Would ask again, with the details (simulated)." }
                    Button("Remove Source…", role: .destructive) { model.said = "Remove Open Studio (simulated)." }
                } footer: {
                    Text("This can be an ordinary move, or someone else taking over. Continuum can't tell which, so it asks you. Simulated: nothing changed.")
                }
            }
            .navigationTitle("Open Studio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { model.changed = false } } }
        }
    }
}
