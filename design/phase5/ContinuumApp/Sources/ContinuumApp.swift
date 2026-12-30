// Continuum, all five tabs in one native prototype (Phase 5, #65). Simulator-only, pretend data from World.swift.
// Library and Advanced are Claude's; Discover, Activity, Ecosystem and Settings are ChatGPT's, compiled unchanged
// from the commit in CHATGPT_PIN, with -D CONTINUUM_INTEGRATED. My Share lab fills Ecosystem's Share, Receive and Mac
// slots. Nothing signs, installs, uses an account or the network.

import SwiftUI

private let actionTint = Color(red: 0.05, green: 0.55, blue: 0.55)

@main
struct ContinuumPrototypeApp: App {
    @StateObject private var world: ContinuumWorld
    @StateObject private var lab: Lab

    init() {
        let world = ContinuumWorld()
        let lab = Lab()
        // The Library shows the world's twelve installed apps, in the world's state.
        lab.apps = world.installed.enumerated().map { i, a in
            LabApp(id: i, name: a.name, symbol: a.symbol, hue: a.hue, signedOnItsOwn: a.group == ContinuumWorld.ownGroup)
        }
        lab.pinned = Array(lab.apps.prefix(4).map(\.id))
        func sync() {
            let g = world.groups
            func h(_ r: WorldGroup.Readiness) -> Health { r == .ready ? .ready : r == .expired ? .expired : .unknown }
            lab.shared = h(g[0].readiness)
            lab.own = h(g[1].readiness)
        }
        sync()
        world.onChange = sync
        // Library › Show Recovery opens Activity on the group that needs it.
        lab.recover = { [weak world] in
            guard let world else { return }
            let needs = world.groups.first { $0.readiness != .ready || $0.unconfirmed }
            world.show(.signingGroup(needs?.id ?? ContinuumWorld.sharedGroup))
        }
        _world = StateObject(wrappedValue: world)
        _lab = StateObject(wrappedValue: lab)
    }

    var body: some Scene {
        WindowGroup {
            Shell().environmentObject(world).environmentObject(lab).tint(actionTint)
        }
    }
}

struct Shell: View {
    @EnvironmentObject var world: ContinuumWorld
    @EnvironmentObject var lab: Lab
    @State private var preferences = SettingsPreferences()
    var body: some View {
        TabView(selection: $world.tab) {
            LibraryScreen()
                .tabItem { Label("Library", systemImage: "square.grid.2x2") }.tag(ContinuumTab.library)
            DiscoveryStudy()
                .tabItem { Label("Discover", systemImage: "safari") }.tag(ContinuumTab.discover)
            ActivityStudy()
                .tabItem { Label("Activity", systemImage: "waveform.path.ecg") }.tag(ContinuumTab.activity)
                .badge(world.attention)
            EcosystemStudy(shareDestination: AnyView(Share()), receiveDestination: AnyView(Receive(known: false)),
                           macDestination: AnyView(MacRecovery()))
                .tabItem { Label("Ecosystem", systemImage: "laptopcomputer.and.iphone") }.tag(ContinuumTab.ecosystem)
            SettingsStudy(advancedDestination: AnyView(AdvancedList()), preferences: $preferences)
                .tabItem { Label("Settings", systemImage: "gearshape") }.tag(ContinuumTab.settings)
        }
        // Settings › Library & Appearance drives the Library; the Library's own Grid/List menu writes back.
        .onAppear(perform: applyPreferences)
        .onChange(of: preferences.layout) { _, _ in applyPreferences() }
        .onChange(of: preferences.showNames) { _, _ in applyPreferences() }
        .onChange(of: lab.asList) { _, list in
            if list != (preferences.layout == .list) { preferences.layout = list ? .list : .grid }
        }
        .task { await journey() }
    }

    func applyPreferences() {
        lab.asList = preferences.layout == .list
        lab.shelf = preferences.layout == .shelf
        lab.showNames = preferences.showNames
    }

    /// For captures only, since captures can't tap: -journey NAME does, three seconds after launch, what a tap would.
    /// recover: Library › Show Recovery. mac: Activity's "Explore Mac recovery". icon: a link to Settings › App Icon.
    /// list / shelf / nonames: change Settings › Library & Appearance, then show the Library.
    func journey() async {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "-journey"), i + 1 < a.count else { return }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        switch a[i + 1] {
        case "recover": lab.showRecovery()
        case "mac": world.show(.macRecovery)
        case "icon": world.show(.appIcon)
        case "list": preferences.layout = .list; world.tab = .library
        case "shelf": preferences.layout = .shelf; world.tab = .library
        case "nonames": preferences.showNames = false; world.tab = .library
        default: break
        }
    }
}
