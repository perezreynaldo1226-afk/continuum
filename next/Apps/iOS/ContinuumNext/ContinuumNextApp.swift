// Continuum Next for iPhone: the first host. Import an app from Files, see what's in it and how it can run, and keep
// a library. It uses the shared engines directly; nothing here signs, installs or uses an account yet.

import ContainerEngine
import ContinuumCore
import SigningEngine
import SwiftUI
import UniformTypeIdentifiers

@main
struct ContinuumNextApp: App {
    @StateObject private var library = Library()
    @State private var tab = "library"
    @State private var path: [UUID] = []

    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                LibraryView(path: $path).tabItem { Label("Library", systemImage: "square.stack") }.tag("library")
                EnginesView().tabItem { Label("Engines", systemImage: "gearshape.2") }.tag("engines")
            }
            .environmentObject(library)
            #if targetEnvironment(simulator)
            // Simulator only, for demonstrations: CONTINUUM_IMPORT=path1:path2 imports those files at launch,
            // CONTINUUM_OPEN=1 opens the first app's details, CONTINUUM_TAB=engines shows the Engines tab.
            .task {
                let environment = ProcessInfo.processInfo.environment
                for path in (environment["CONTINUUM_IMPORT"] ?? "").split(separator: ":") {
                    await library.importPackage(from: URL(fileURLWithPath: String(path)))
                }
                if environment["CONTINUUM_OPEN"] == "1", let first = library.entries.first { path = [first.id] }
                if let wanted = environment["CONTINUUM_TAB"] { tab = wanted }
            }
            #endif
        }
    }
}

// MARK: Library

struct Entry: Codable, Identifiable, Equatable {
    var record: AppRecord
    var report: PackageReport
    var id: UUID { record.id }
}

@MainActor
final class Library: ObservableObject {
    @Published private(set) var entries: [Entry] = []
    @Published var problem: String?

    private let root: URL = {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Library")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    private var index: URL { root.appendingPathComponent("library.json") }

    init() {
        entries = (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: index))) ?? []
    }

    func importPackage(from picked: URL) async {
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        let stored = root.appendingPathComponent(UUID().uuidString + ".ipa")
        do {
            try FileManager.default.copyItem(at: picked, to: stored)
            let report = try await Task.detached { try ContainerEngine().inspect(stored) }.value
            if let existing = entries.first(where: { $0.report.digest == report.digest }) {
                try? FileManager.default.removeItem(at: stored)
                problem = "\(existing.report.name) \(existing.record.version) is already in the library."
                return
            }
            let modes = ContainerEngine().assess(report)
            let mode: ExecutionMode = (try? modes[.native]?.get()) != nil ? .native : .hosted
            let record = AppRecord(name: report.name, bundleIdentifier: report.app.identifier, version: report.app.version ?? "?",
                                   source: report.digest, mode: mode)
            try FileManager.default.moveItem(at: stored, to: root.appendingPathComponent(record.id.uuidString + ".ipa"))
            entries.append(Entry(record: record, report: report))
            try save()
        } catch let error as EngineError {
            try? FileManager.default.removeItem(at: stored)
            problem = error.message
        } catch {
            try? FileManager.default.removeItem(at: stored)
            problem = "The file couldn't be imported."
        }
    }

    func remove(_ entry: Entry) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(entry.id.uuidString + ".ipa"))
        entries.removeAll { $0.id == entry.id }
        try? save()
    }

    private func save() throws {
        try JSONEncoder().encode(entries).write(to: index, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

struct LibraryView: View {
    @EnvironmentObject private var library: Library
    @Binding var path: [UUID]
    @State private var picking = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if library.entries.isEmpty {
                    ContentUnavailableView("No apps yet", systemImage: "square.stack",
                                           description: Text("Import an app file (.ipa) from Files to see what's inside it."))
                }
                ForEach(library.entries) { entry in
                    NavigationLink(value: entry.id) { AppRow(entry: entry) }
                }
                .onDelete { offsets in offsets.map { library.entries[$0] }.forEach(library.remove) }
            }
            .navigationTitle("Library")
            .navigationDestination(for: UUID.self) { id in
                if let entry = library.entries.first(where: { $0.id == id }) { AppDetail(entry: entry) }
            }
            .toolbar {
                Button { picking = true } label: { Label("Import", systemImage: "plus") }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data]) { result in
                if case .success(let url) = result { Task { await library.importPackage(from: url) } }
            }
            .alert("Can't import", isPresented: Binding(get: { library.problem != nil }, set: { if !$0 { library.problem = nil } })) {
                Button("OK") { library.problem = nil }
            } message: { Text(library.problem ?? "") }
        }
    }
}

struct AppRow: View {
    let entry: Entry
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.report.name).font(.headline)
            Text("\(entry.record.version) · \(entry.report.parts.count) part\(entry.report.parts.count == 1 ? "" : "s") · \(ByteCountFormatter.string(fromByteCount: Int64(entry.report.digest.size), countStyle: .file))")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }
}

struct AppDetail: View {
    let entry: Entry

    var body: some View {
        let modes = ContainerEngine().assess(entry.report)
        List {
            Section("App") {
                LabeledContent("Identifier", value: entry.report.app.identifier)
                LabeledContent("Version", value: entry.record.version)
                LabeledContent("Requires", value: "iOS \(entry.report.app.minimumOS ?? "?")")
                LabeledContent("Fingerprint") { Text(String(entry.report.digest.sha256.prefix(16)) + "…").monospaced() }
            }
            Section("How it can run") {
                ModeRow(title: "Installed as its own app", result: modes[.native])
                ModeRow(title: "Inside Continuum", result: modes[.hosted])
            }
            Section("Parts") {
                ForEach(entry.report.parts, id: \.path) { part in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(part.path.isEmpty ? "The app" : part.path).font(.subheadline.weight(.medium))
                        Text("\(part.identifier) · \(part.architectures.joined(separator: ", "))\(part.encrypted ? " · encrypted" : "")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if !entry.report.notes.isEmpty {
                Section("Notes") { ForEach(entry.report.notes, id: \.self) { Text($0).font(.callout) } }
            }
        }
        .navigationTitle(entry.report.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct ModeRow: View {
    let title: String
    let result: Result<Void, EngineError>?
    var body: some View {
        switch result {
        case .success?: Label(title, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failure(let error)?:
            VStack(alignment: .leading, spacing: 2) {
                Label(title, systemImage: "xmark.circle").foregroundStyle(.secondary)
                Text(error.message).font(.caption).foregroundStyle(.secondary)
            }
        case nil: Label(title, systemImage: "questionmark.circle")
        }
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
