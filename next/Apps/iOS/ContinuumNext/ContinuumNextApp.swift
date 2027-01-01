// Continuum Next for iPhone: the first host. The Library (import from Files, repositories, updates) is Gemini's
// LibraryUI over the shared engines; Engines lists what each engine can do. Nothing here signs, installs or uses an
// account yet.

import ContainerEngine
import ContinuumCore
import LibraryEngine
import LibraryUI
import SigningEngine
import SwiftUI

@main
struct ContinuumNextApp: App {
    @StateObject private var library = LibraryHost.make()
    @State private var tab = "library"

    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                LibraryRootView(viewModel: library).tabItem { Label("Library", systemImage: "square.stack") }.tag("library")
                EnginesView().tabItem { Label("Engines", systemImage: "gearshape.2") }.tag("engines")
            }
            #if targetEnvironment(simulator)
            // Simulator only, for demonstrations: CONTINUUM_IMPORT=path1:path2 imports those files at launch,
            // CONTINUUM_TAB=engines shows the Engines tab.
            .task {
                let environment = ProcessInfo.processInfo.environment
                await library.reload()
                for path in (environment["CONTINUUM_IMPORT"] ?? "").split(separator: ":") {
                    _ = await library.importPackage(from: URL(fileURLWithPath: String(path)))
                }
                if let wanted = environment["CONTINUUM_TAB"] { tab = wanted }
            }
            #endif
        }
    }
}

// MARK: Library (Gemini's LibraryEngine and LibraryUI, with the shared ContainerEngine as its package reader)

@MainActor
enum LibraryHost {
    static func make() -> LibraryViewModel {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Catalog")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = AppCatalogStore(fileURL: root.appendingPathComponent("catalog.json"))
        let importer = LibraryImporter(container: ContainerEngine(), catalog: store, packagesDirectory: root.appendingPathComponent("packages"))
        return LibraryViewModel(store: store, importer: importer,
                                downloadManager: LibraryDownloadManager(transport: HTTPSLibraryDownloadTransport(),
                                                                        stagingDirectory: root.appendingPathComponent("downloads"),
                                                                        importer: importer),
                                repositoryStore: RepositoryStore(fileURL: root.appendingPathComponent("repositories.json")))
    }
}

// MARK: Engines

struct EnginesView: View {
    let capabilities = ContainerEngine.capabilities + SigningEngine.capabilities

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(capabilities, id: \.name) { capability in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("\(capability.engine.rawValue.capitalized): \(capability.name)")
                                Spacer()
                                Text(label(capability.status)).font(.caption.weight(.semibold)).foregroundStyle(color(capability.status))
                            }
                            Text(capability.note).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("Only what has actually been shown to work is marked as working. Connect and Renewal join when their engines are merged.")
                }
            }
            .navigationTitle("Engines")
        }
    }

    func label(_ status: EngineCapability.Status) -> String {
        switch status {
        case .unavailable: return "Not yet"
        case .simulated: return "Simulated"
        case .macOnly: return "Mac only"
        case .deviceTested: return "On iPhone"
        }
    }

    func color(_ status: EngineCapability.Status) -> Color {
        switch status {
        case .unavailable: return .secondary
        case .simulated, .macOnly: return .orange
        case .deviceTested: return .green
        }
    }
}
