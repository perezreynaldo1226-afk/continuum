// Continuum Next — LibraryUI: Reusable SwiftUI views for iOS 16+ and macOS 13+ hosts.

import ContinuumCore
import LibraryEngine
import SwiftUI
import UniformTypeIdentifiers

public struct LibraryRootView: View {
    @ObservedObject private var viewModel: LibraryViewModel
    @State private var isPickingPackage = false
    @State private var isShowingRepos = false

    public init(viewModel: LibraryViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        NavigationStack {
            List {
                if let fraction = viewModel.activeDownloadFraction {
                    Section {
                        ProgressView(value: fraction) {
                            Text("Downloading package…")
                                .font(.subheadline)
                        }
                        .tint(.continuumAction)
                    }
                }

                if viewModel.filteredEntries.isEmpty {
                    emptyState
                } else {
                    Section {
                        ForEach(viewModel.filteredEntries) { entry in
                            NavigationLink(value: entry.id) {
                                LibraryAppRow(
                                    entry: entry,
                                    availableUpdate: viewModel.availableUpdate(for: entry)?.version
                                )
                            }
                            .contextMenu {
                                if let onInstall = viewModel.onRequestInstall {
                                    Button("Prepare Install") { onInstall(entry) }
                                }
                                Button("Remove", role: .destructive) {
                                    Task { await viewModel.remove(id: entry.id) }
                                }
                            }
                        }
                        .onDelete { offsets in
                            let targets = offsets.map { viewModel.filteredEntries[$0].id }
                            Task {
                                for id in targets {
                                    await viewModel.remove(id: id)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Library")
            .searchable(text: $viewModel.searchQuery, prompt: "Search apps or bundle IDs")
            .navigationDestination(for: UUID.self) { id in
                if let entry = viewModel.entries.first(where: { $0.id == id }) {
                    LibraryAppDetailView(entry: entry, viewModel: viewModel)
                } else {
                    Text("App no longer in catalog.")
                        .foregroundStyle(.secondary)
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .automatic) {
                    Picker("Mode", selection: $viewModel.modeFilter) {
                        Text("All").tag(ExecutionMode?.none)
                        Text("Native").tag(ExecutionMode?.some(.native))
                        Text("Hosted").tag(ExecutionMode?.some(.hosted))
                    }
                    .pickerStyle(.menu)

                    Button {
                        isShowingRepos = true
                    } label: {
                        Label("Repos", systemImage: "shippingbox")
                    }
                    .libraryMinTouchTarget()

                    Button {
                        isPickingPackage = true
                    } label: {
                        Label("Import", systemImage: "plus")
                    }
                    .tint(.continuumAction)
                    .libraryMinTouchTarget()
                }
            }
            .fileImporter(
                isPresented: $isPickingPackage,
                allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data]
            ) { result in
                if case .success(let url) = result {
                    Task { await viewModel.importPackage(from: url) }
                }
            }
            .sheet(isPresented: $isShowingRepos) {
                RepositoryBrowserView(viewModel: viewModel)
            }
            .alert(
                "Library Notice",
                isPresented: Binding(
                    get: { viewModel.problemMessage != nil },
                    set: { if !$0 { viewModel.problemMessage = nil } }
                )
            ) {
                Button("OK") { viewModel.problemMessage = nil }
            } message: {
                Text(viewModel.problemMessage ?? "")
            }
            .task {
                await viewModel.reload()
            }
        }
        .tint(.continuumAction)
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "square.stack")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(viewModel.entries.isEmpty ? "No apps yet" : "No matching apps")
                .font(.headline)
            Text(
                viewModel.entries.isEmpty
                    ? "Import an .ipa file or browse a repository to add apps to your library."
                    : "Try clearing your search or changing the mode filter."
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }
}

public struct LibraryAppRow: View {
    public let entry: CatalogEntry
    public let availableUpdate: RepositoryAppVersion?

    public init(entry: CatalogEntry, availableUpdate: RepositoryAppVersion? = nil) {
        self.entry = entry
        self.availableUpdate = availableUpdate
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(entry.record.name)
                    .font(.headline)
                Spacer()
                if let availableUpdate {
                    Text("Update \(availableUpdate.version)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.continuumAction)
                }
                Text(entry.record.mode == .native ? "Native" : "Hosted")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            Text("\(entry.record.version) · \(entry.record.bundleIdentifier) · \(ByteCountFormatter.string(fromByteCount: Int64(entry.record.source.size), countStyle: .file))")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.vertical, 2)
    }
}

public struct LibraryAppDetailView: View {
    public let entry: CatalogEntry
    @ObservedObject private var viewModel: LibraryViewModel

    public init(entry: CatalogEntry, viewModel: LibraryViewModel) {
        self.entry = entry
        self.viewModel = viewModel
    }

    public var body: some View {
        let update = viewModel.availableUpdate(for: entry)
        List {
            Section("App") {
                LabeledContent("Identifier", value: entry.record.bundleIdentifier)
                LabeledContent("Version", value: entry.record.version)
                LabeledContent("Execution Mode", value: entry.record.mode == .native ? "Native app" : "Hosted inside Continuum")
                LabeledContent("Origin", value: originLabel(entry.origin))
                LabeledContent("Fingerprint", value: String(entry.record.source.sha256.prefix(16)) + "…")
                    .font(.body.monospaced())
            }

            if let update {
                Section("Repository Update") {
                    LabeledContent("Available Version", value: update.version.version)
                    if let notes = update.version.localizedDescription, !notes.isEmpty {
                        Text(notes).font(.callout)
                    }
                    if viewModel.downloadManager != nil {
                        Button("Download \(update.version.version)") {
                            Task { await viewModel.downloadAndImport(version: update.version, from: update.catalog) }
                        }
                        .tint(.continuumAction)
                        .disabled(viewModel.isBusy)
                        .libraryMinTouchTarget()
                    }
                }
            }

            if let onInstall = viewModel.onRequestInstall {
                Section("Actions") {
                    Button("Prepare Signing & Install") {
                        onInstall(entry)
                    }
                    .tint(.continuumAction)
                    .libraryMinTouchTarget()
                }
            }

            if !entry.record.installations.isEmpty {
                Section("Installations") {
                    ForEach(entry.record.installations, id: \.installedIdentifier) { install in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(install.installedIdentifier)
                                .font(.subheadline.weight(.medium))
                            if let expires = install.expiresAt {
                                Text("Expires \(expires.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(.continuumRenewal)
                            }
                            if let evidence = install.dataEvidence {
                                Text(evidence.kept ? "Data continuity verified" : "Data continuity recorded")
                                    .font(.caption)
                                    .foregroundStyle(evidence.kept ? .green : .secondary)
                            }
                        }
                    }
                }
            }

            if !entry.compatibilityNotes.isEmpty {
                Section("Compatibility Notes") {
                    ForEach(entry.compatibilityNotes, id: \.self) { note in
                        Text(note).font(.callout)
                    }
                }
            }
        }
        .navigationTitle(entry.record.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func originLabel(_ origin: AppOrigin) -> String {
        switch origin {
        case .localImport:
            return "Local file"
        case .repository(_, let name):
            return name ?? "Repository"
        case .signedUpdate(let channel, let sequence):
            return "\(channel) (#\(sequence))"
        }
    }
}

public struct RepositoryBrowserView: View {
    @ObservedObject private var viewModel: LibraryViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var isPickingFeed = false
    @State private var isAddingFeedURL = false
    @State private var feedURLInput = ""

    public init(viewModel: LibraryViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        NavigationStack {
            List {
                if viewModel.repositories.isEmpty {
                    VStack(spacing: 8) {
                        Text("No repositories added")
                            .font(.headline)
                        Text("Import an AltStore/SideStore JSON feed to browse apps and updates.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                } else {
                    ForEach(viewModel.repositories, id: \.name) { repo in
                        Section {
                            ForEach(repo.apps) { app in
                                HStack(alignment: .top, spacing: 10) {
                                    if let iconURL = app.iconURL {
                                        AsyncImage(url: iconURL) { phase in
                                            switch phase {
                                            case .success(let image):
                                                image
                                                    .resizable()
                                                    .scaledToFill()
                                            default:
                                                Image(systemName: "app.dashed")
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        .frame(width: 36, height: 36)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        .accessibilityHidden(true)
                                    }

                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            Text(app.name).font(.headline)
                                            Spacer()
                                            if let latest = app.latestVersion {
                                                Text(latest.minOSVersion.map { "\($0)+ · \(latest.version)" } ?? latest.version)
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        Text(app.developerName.map { "\($0) · \(app.bundleIdentifier)" } ?? app.bundleIdentifier)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        if let latest = app.latestVersion, viewModel.downloadManager != nil {
                                            Button("Download \(latest.version)") {
                                                Task {
                                                    await viewModel.downloadAndImport(version: latest, from: repo)
                                                }
                                            }
                                            .tint(.continuumAction)
                                            .disabled(viewModel.isBusy)
                                            .libraryMinTouchTarget()
                                        }
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        } header: {
                            HStack {
                                Text(repo.name)
                                Spacer()
                                Button("Remove", role: .destructive) {
                                    Task { await viewModel.removeRepository(named: repo.name) }
                                }
                                .font(.caption)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Repositories")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .libraryMinTouchTarget()
                }
                ToolbarItem(placement: .automatic) {
                    HStack(spacing: 12) {
                        if viewModel.downloadManager != nil, !viewModel.repositories.isEmpty {
                            Button {
                                Task { await viewModel.refreshRepositories() }
                            } label: {
                                Label("Refresh", systemImage: "arrow.clockwise")
                            }
                            .disabled(viewModel.isBusy)
                            .libraryMinTouchTarget()
                        }

                        Menu {
                            if viewModel.downloadManager != nil {
                                Button {
                                    feedURLInput = ""
                                    isAddingFeedURL = true
                                } label: {
                                    Label("Add Feed URL…", systemImage: "link.badge.plus")
                                }
                            }
                            Button {
                                isPickingFeed = true
                            } label: {
                                Label("Import Feed JSON…", systemImage: "doc.badge.plus")
                            }
                        } label: {
                            Label("Add Feed", systemImage: "plus")
                        }
                        .libraryMinTouchTarget()
                    }
                }
            }
            .alert("Add Repository URL", isPresented: $isAddingFeedURL) {
                TextField("https://example.com/apps.json", text: $feedURLInput)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .autocorrectionDisabled()
                Button("Add") {
                    let trimmed = feedURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let url = URL(string: trimmed) {
                        Task { _ = await viewModel.addRepository(fromURL: url) }
                    } else {
                        viewModel.problemMessage = "Enter a valid HTTPS repository URL."
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Enter an HTTPS AltStore/SideStore repository feed URL.")
            }
            .fileImporter(
                isPresented: $isPickingFeed,
                allowedContentTypes: [.json]
            ) { result in
                if case .success(let url) = result {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) {
                        Task { _ = await viewModel.addRepository(from: data, sourceURL: url) }
                    } else {
                        viewModel.problemMessage = "Could not read repository JSON file."
                    }
                }
            }
        }
        .tint(.continuumAction)
    }
}
