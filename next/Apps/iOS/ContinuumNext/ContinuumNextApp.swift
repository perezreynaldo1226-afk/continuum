// Continuum Next for iPhone: the first host. The Library (import from Files, repositories, updates) is Gemini's
// LibraryUI over the shared engines; Hosted runs apps inside Continuum, each with its own data; Engines lists what
// each engine can do. Nothing here signs, installs or uses an account yet.

import ContainerEngine
import ContainerRuntime
import ContinuumCore
import LibraryEngine
import LibraryUI
import SigningEngine
import SwiftUI

/// Before any of Continuum's own interface: if a hosted app was asked for, it runs instead, in this process.
@main
enum HostEntry {
    static let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    static let hosted = HostedStore(root: root)
    static let problems = root.appendingPathComponent("Problems", isDirectory: true)

    static func main() {
        let app = hosted.takeLaunch()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let running = app.map { "\($0.name) (\($0.bundleIdentifier)), hosted in Continuum \(version)" } ?? "Continuum \(version)"
        CrashLog.start(in: problems, running: running)
        #if targetEnvironment(simulator)
        // Simulator only, to check problem reports: CONTINUUM_CRASH_TEST=1 ends this run with a failed check.
        if ProcessInfo.processInfo.environment["CONTINUUM_CRASH_TEST"] == "1" {
            let empty: [Int] = []
            print("Crash test: reading an empty list")
            _ = empty[0]
        }
        #endif
        if let app {
            do {
                let loaded = try HostedRuntime.load(app, store: hosted)
                HostedRuntime.run(app, store: hosted, loaded: loaded)
            } catch {
                // Continuum starts as usual and says why.
                let reason = (error as? HostedRuntime.Failure)?.reason ?? "\(app.name) couldn't start."
                CrashLog.note("Couldn't start \(app.name)", reason, running: running)
                UserDefaults.standard.set(reason, forKey: "hostedFailure")
            }
        }
        ContinuumNextApp.main()
    }
}

struct ContinuumNextApp: App {
    @StateObject private var library = LibraryHost.make()
    @State private var tab = "library"
    @State private var crash: CrashLog.Report?

    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                LibraryRootView(viewModel: library).tabItem { Label("Library", systemImage: "square.stack") }.tag("library")
                HostedView(library: library).tabItem { Label("Hosted", systemImage: "shippingbox") }.tag("hosted")
                EnginesView().tabItem { Label("Engines", systemImage: "gearshape.2") }.tag("engines")
            }
            .alert(crash.map { "Closed unexpectedly: \($0.code)" } ?? "", isPresented: Binding(get: { crash != nil }, set: { if !$0 { crash = nil } })) {
                Button("Copy Report") { UIPasteboard.general.string = crash?.text; crash = nil }
                Button("OK", role: .cancel) { crash = nil }
            } message: {
                Text("While running \(crash?.running ?? ""). The report is kept in Engines › Problem reports; copy it to pass it on.")
            }
            .onAppear { crash = CrashLog.unseen(in: HostEntry.problems).first }
            #if targetEnvironment(simulator)
            // Simulator only, for demonstrations: CONTINUUM_IMPORT=path1:path2 imports those files at launch,
            // CONTINUUM_TAB=engines shows the Engines tab, CONTINUUM_HOST=1 prepares every Library app that can be
            // hosted and asks for the first to run at the next launch.
            .task {
                let environment = ProcessInfo.processInfo.environment
                await library.reload()
                for path in (environment["CONTINUUM_IMPORT"] ?? "").split(separator: ":") {
                    _ = await library.importPackage(from: URL(fileURLWithPath: String(path)))
                }
                if environment["CONTINUUM_HOST"] == "1" {
                    for entry in library.entries { try? HostedView.prepare(entry, library: library) }
                    if let first = HostEntry.hosted.apps().first { try? HostEntry.hosted.requestLaunch(first) }
                }
                if let wanted = environment["CONTINUUM_TAB"] { tab = wanted }
            }
            #endif
        }
    }
}

// MARK: Hosted

struct HostedView: View {
    @ObservedObject var library: LibraryViewModel
    @State private var apps = HostEntry.hosted.apps()
    @State private var problem = UserDefaults.standard.string(forKey: "hostedFailure")
    @State private var starting: HostedApp?

    /// Prepares a Library app to run inside Continuum, with an empty data folder of its own.
    static func prepare(_ entry: CatalogEntry, library: LibraryViewModel) throws {
        guard !HostEntry.hosted.apps().contains(where: { $0.id == entry.id }) else { return }
        guard let package = library.importer.stagedURL(for: entry) else { throw EngineError(.container, .invalidPackage, "The Library has no copy of it.") }
        let report = try ContainerEngine().inspect(package)
        guard report.digest == entry.record.source else { throw EngineError(.container, .invalidPackage, "The Library's copy changed.") }
        _ = try HostEntry.hosted.prepare(package, report: report, id: entry.id)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(apps) { app in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.name).font(.headline)
                                Text(app.bundleIdentifier).font(.footnote.monospaced()).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Run") { starting = app }.buttonStyle(.borderedProminent)
                        }
                    }
                    .onDelete { offsets in
                        for app in offsets.map({ apps[$0] }) { try? HostEntry.hosted.remove(app) }
                        apps = HostEntry.hosted.apps()
                    }
                } footer: {
                    Text("Each app runs inside Continuum with its own data, apart from Continuum's and every other app's. Removing one deletes its data.")
                }
                let candidates = library.entries.filter { entry in !apps.contains { $0.id == entry.id } }
                if !candidates.isEmpty {
                    Section("From the Library") {
                        ForEach(candidates) { entry in
                            Button("Prepare \(entry.record.name)") {
                                do { try Self.prepare(entry, library: library) } catch { problem = (error as? EngineError)?.message ?? "It couldn't be prepared." }
                                apps = HostEntry.hosted.apps()
                            }
                        }
                    }
                }
            }
            .navigationTitle("Hosted")
            .overlay { if apps.isEmpty && library.entries.isEmpty { ContentUnavailableView("Nothing hosted", systemImage: "shippingbox", description: Text("Import an app in the Library first.")) } }
            .onAppear { apps = HostEntry.hosted.apps() }
            .alert("Run \(starting?.name ?? "")?", isPresented: Binding(get: { starting != nil }, set: { if !$0 { starting = nil } })) {
                Button("Close and Run") {
                    if let app = starting { try? HostEntry.hosted.requestLaunch(app); exit(0) }
                }
                Button("Cancel", role: .cancel) { starting = nil }
            } message: { Text("Continuum closes. Tap its icon and \(starting?.name ?? "the app") starts inside it. To come back, tap the Continuum button at the top of the app, then Continuum's icon.") }
            .alert("Couldn't run", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil; UserDefaults.standard.removeObject(forKey: "hostedFailure") } })) {
                Button("OK") { problem = nil; UserDefaults.standard.removeObject(forKey: "hostedFailure") }
            } message: { Text(problem ?? "") }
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
    @State private var reports: [CrashLog.Report] = []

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
                Section {
                    if reports.isEmpty { Text("No problems recorded.").foregroundStyle(.secondary) }
                    ForEach(reports) { report in
                        NavigationLink {
                            ScrollView { Text(report.text).font(.caption.monospaced()).textSelection(.enabled).padding() }
                                .navigationTitle(report.code)
                                .toolbar { Button("Copy") { UIPasteboard.general.string = report.text } }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(report.code).font(.subheadline.weight(.semibold))
                                Text("\(report.running) · \(report.date.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { offsets in
                        for report in offsets.map({ reports[$0] }) { CrashLog.remove(report, in: HostEntry.problems) }
                        reports = CrashLog.reports(in: HostEntry.problems)
                    }
                } header: { Text("Problem reports") } footer: {
                    Text("When Continuum or a hosted app ends unexpectedly or can't start, what happened is kept here. Nothing is sent anywhere; copy a report to pass it on.")
                }
            }
            .navigationTitle("Engines")
            .onAppear { reports = CrashLog.reports(in: HostEntry.problems) }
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
