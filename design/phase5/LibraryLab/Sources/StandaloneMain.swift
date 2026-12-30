// The Library lab on its own. The combined prototype (../ContinuumApp) leaves this file out.

import SwiftUI

@main
struct LibraryLabApp: App {
    @StateObject private var lab = Lab()
    var body: some Scene {
        WindowGroup {
            TabView {
                LibraryScreen().tabItem { Label("Library", systemImage: "square.grid.2x2") }
                Placeholder(title: "Discover").tabItem { Label("Discover", systemImage: "safari") }
                Placeholder(title: "Activity").tabItem { Label("Activity", systemImage: "waveform.path.ecg") }
                Placeholder(title: "Ecosystem").tabItem { Label("Ecosystem", systemImage: "laptopcomputer.and.iphone") }
                Placeholder(title: "Settings").tabItem { Label("Settings", systemImage: "gearshape") }
            }
            .environmentObject(lab)
        }
    }
}

struct Placeholder: View {
    let title: String
    var body: some View {
        NavigationStack {
            ContentUnavailableView(title, systemImage: "hammer", description: Text("Not part of this study."))
                .navigationTitle(title)
        }
    }
}

