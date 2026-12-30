// Continuum, all five tabs in one native prototype (Phase 5, #65). Simulator-only, pretend data from World.swift.
// Library and Advanced are Claude's; Discover, Activity, Ecosystem and Settings are ChatGPT's, compiled unchanged
// from the commit in CHATGPT_PIN. Nothing signs, installs, uses an account or the network.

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
                .task {
                    // For captures only: -journey recover presses Library › Show Recovery three seconds after launch.
                    let a = ProcessInfo.processInfo.arguments
                    if let i = a.firstIndex(of: "-journey"), i + 1 < a.count, a[i + 1] == "recover" {
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        lab.showRecovery()
                    }
                }
        }
    }
}

struct Shell: View {
    @EnvironmentObject var world: ContinuumWorld
    var body: some View {
        TabView(selection: $world.tab) {
            LibraryScreen()
                .tabItem { Label("Library", systemImage: "square.grid.2x2") }.tag(ContinuumTab.library)
            DiscoveryStudy()
                .tabItem { Label("Discover", systemImage: "safari") }.tag(ContinuumTab.discover)
            ActivityStudy()
                .tabItem { Label("Activity", systemImage: "waveform.path.ecg") }.tag(ContinuumTab.activity)
                .badge(world.attention)
            EcosystemStudy()
                .tabItem { Label("Ecosystem", systemImage: "laptopcomputer.and.iphone") }.tag(ContinuumTab.ecosystem)
            SettingsStudy(advancedDestination: AnyView(AdvancedList()))
                .tabItem { Label("Settings", systemImage: "gearshape") }.tag(ContinuumTab.settings)
        }
    }
}
