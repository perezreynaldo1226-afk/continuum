import AppKit
import ContinuumCore
import LibraryUI
import SwiftUI

// Adapts the original Continuum Mac tab shell (PR #97) to the shared Next engines.
@main
@MainActor
struct ContinuumNextMacApp: App {
    @StateObject private var workspace = MacWorkspace()

    var body: some Scene {
        WindowGroup("Continuum") {
            TabView(selection: $workspace.selectedTab) {
                OverviewView(workspace: workspace)
                    .tabItem { Label("Overview", systemImage: "square.grid.2x2") }
                    .tag(MacWorkspace.Tab.overview)
                MacSetupView(workspace: workspace)
                    .tabItem { Label("Setup", systemImage: "iphone") }
                    .tag(MacWorkspace.Tab.setup)
                Group {
                    if let library = workspace.library {
                        LibraryRootView(viewModel: library)
                    } else {
                        Text(workspace.libraryError ?? "Library unavailable").foregroundStyle(.secondary)
                    }
                }
                .tabItem { Label("Library", systemImage: "square.stack") }
                .tag(MacWorkspace.Tab.library)
                InstallReviewView(workspace: workspace)
                    .tabItem { Label("Install & refresh", systemImage: "arrow.down.app") }
                    .tag(MacWorkspace.Tab.install)
                SigningView(workspace: workspace)
                    .tabItem { Label("Signing", systemImage: "signature") }
                    .tag(MacWorkspace.Tab.signing)
                MacAccountView(workspace: workspace)
                    .tabItem { Label("Account", systemImage: "person.crop.circle") }
                    .tag(MacWorkspace.Tab.account)
                UpdateLabView(workspace: workspace)
                    .tabItem { Label("Update lab", systemImage: "arrow.down.circle") }
                    .tag(MacWorkspace.Tab.updates)
                ActivityView(workspace: workspace)
                    .tabItem { Label("Activity", systemImage: "clock.arrow.circlepath") }
                    .tag(MacWorkspace.Tab.activity)
            }
            .frame(minWidth: 680, minHeight: 640)
            .tint(.teal)
            .task { await workspace.checkBundledPhone() }
        }
    }
}

@MainActor
private struct OverviewView: View {
    @ObservedObject var workspace: MacWorkspace

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 12) {
                    Image(systemName: "infinity").font(.system(size: 32, weight: .medium)).accessibilityHidden(true)
                    Text("Continuum").font(.system(.largeTitle, design: .rounded, weight: .semibold))
                }
                Text("Mac companion · development build").font(.title2)
                GroupBox("Devices") {
                    DevicesSummary(workspace: workspace).padding(8)
                }
                USBMuxPresenceBox()
                GroupBox("Package") {
                    PackageSummary(workspace: workspace).padding(8)
                }
                GroupBox("Set up Continuum") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(workspace.bundledPhoneStatus)
                        if let artifact = workspace.bundledPhone {
                            Text("Continuum \(artifact.pin.version) · build \(artifact.pin.build)").foregroundStyle(.secondary)
                        }
                        Button("Open Setup") { workspace.selectedTab = .setup }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
                GroupBox("Signing account") {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Local signing identity and profile", systemImage: "person.crop.circle")
                        Text("Open Signing to check existing local identities, select a profile and prepare the Sentinel fixture.")
                            .font(.callout).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
                GroupBox("Installation and renewal") {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Local package inspection and identifier planning", systemImage: "checkmark.circle")
                        Label("Supervised Sentinel install and wireless renewal in Signing", systemImage: "arrow.clockwise")
                        Button("Open Signing") { workspace.selectedTab = .signing }
                        Text("General installation and scheduled renewal remain unqualified.").font(.callout).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
            }.padding(28).frame(maxWidth: 940, alignment: .leading)
        }
    }
}

@MainActor
private struct DevicesSummary: View {
    @ObservedObject var workspace: MacWorkspace

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                Text(workspace.inventoryMessage).foregroundStyle(.secondary)
                    .accessibilityIdentifier("devicesStatus")
                Spacer()
                if workspace.scanning { ProgressView().controlSize(.small) }
                Button("Look for devices") { workspace.discover() }.disabled(workspace.scanning)
            }
            ForEach(workspace.records) { item in
                HStack {
                    VStack(alignment: .leading) {
                        Text(item.name).font(.headline)
                        Text("iOS \(item.osVersion)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(item.transports.isEmpty ? "No selectable route" :
                            item.transports.map { $0 == .usb ? "USB" : "Network" }.joined(separator: " · "))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

@MainActor
private struct PackageSummary: View {
    @ObservedObject var workspace: MacWorkspace

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(workspace.package?.name ?? "No package chosen").font(.headline)
                Spacer()
                if workspace.reading { ProgressView().controlSize(.small) }
                Button("Choose IPA…") { workspace.choosePackage() }.disabled(workspace.reading)
            }
            if let report = workspace.package {
                Grid(alignment: .leading, verticalSpacing: 4) {
                    row("Identifier", report.app.identifier)
                    row("Version", report.app.version ?? "Unknown")
                    row("Parts", "\(report.parts.count)")
                    row("Size", ByteCountFormatter.string(fromByteCount: Int64(report.digest.size), countStyle: .file))
                    row("SHA-256", report.digest.sha256)
                }.textSelection(.enabled)
                ForEach([ExecutionMode.native, .hosted], id: \.rawValue) { mode in
                    if let result = workspace.eligibility[mode] {
                        switch result {
                        case .success:
                            Label("\(mode == .native ? "Native" : "Hosted"): preliminary eligibility", systemImage: "checkmark.circle")
                        case .failure(let error):
                            Label("\(mode == .native ? "Native" : "Hosted"): \(error.message)", systemImage: "exclamationmark.circle")
                        }
                    }
                }
                ForEach(report.parts, id: \.path) { part in
                    Text("\(part.path.isEmpty ? "App" : part.path) · \(part.signed ? "Signature present" : "Unsigned")")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(report.notes, id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary) }
                Text("Read-only inspection. A signature claim is not verification, and eligibility is not runtime proof.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let error = workspace.packageError {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value).font(title == "SHA-256" ? .system(.caption, design: .monospaced) : .body)
        }
    }
}

@MainActor
private struct InstallReviewView: View {
    @ObservedObject var workspace: MacWorkspace
    @State private var showReview = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Install & refresh").font(.title.bold())
                Picker("Operation", selection: $workspace.action) {
                    ForEach(MacWorkspace.Action.allCases, id: \.rawValue) { action in Text(action.rawValue).tag(action) }
                }.pickerStyle(.segmented)
                GroupBox("Package") {
                    PackageSummary(workspace: workspace).padding(8)
                }
                GroupBox("Connection") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Transport", selection: $workspace.transport) {
                            Text("USB").tag(DeviceRecord.Transport.usb)
                            Text("Wireless").tag(DeviceRecord.Transport.network)
                        }.pickerStyle(.segmented).disabled(workspace.scanning)
                        DevicesSummary(workspace: workspace)
                        Picker("Device", selection: $workspace.selectedDevice) {
                            Text("Select a device").tag(Optional<DeviceRecord.ID>.none)
                            ForEach(workspace.routeChoices) { item in Text(item.name).tag(Optional(item.id)) }
                        }.disabled(workspace.scanning || workspace.routeChoices.isEmpty)
                        Text("A listed connection is not proof of authenticated reachability. An idle device may not offer a route.")
                            .font(.callout).foregroundStyle(.secondary)
                    }.padding(8)
                }
                GroupBox("Identifier plan") {
                    VStack(alignment: .leading, spacing: 8) {
                        if workspace.action == .install {
                            HStack {
                                TextField("Development team ID", text: $workspace.team).textFieldStyle(.roundedBorder)
                                Button("Preview identifiers") { workspace.planIdentifiers() }
                                    .disabled(workspace.package == nil || workspace.team.isEmpty || workspace.reading)
                            }
                            ForEach(workspace.plannedParts, id: \.path) { part in
                                Text(part.installedIdentifier).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            }
                            if let error = workspace.planError { Text(error).foregroundStyle(.red) }
                            Text("Preview only; no App ID or profile is created.")
                                .font(.callout).foregroundStyle(.secondary)
                        } else {
                            Text("Refresh requires the existing installation's verified identifiers, profile expiry and data baseline.")
                                .foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
                GroupBox("Readiness") {
                    VStack(alignment: .leading, spacing: 9) {
                        status("Local package inspected", done: workspace.package != nil)
                        status("Candidate route selected", done: workspace.chosen != nil)
                        status("Real signing and profile verification", done: false)
                        status("Authenticated device and exact route", done: false)
                        status("Verified installation and readback", done: false)
                        Divider()
                        HStack {
                            Button("Review selection…") { showReview = true }.disabled(!workspace.canReview)
                            Spacer()
                            Button("Open Signing") { workspace.selectedTab = .signing }
                                .disabled(workspace.package == nil)
                            Text("Supervised Sentinel only").font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
            }.padding(24).frame(maxWidth: 940, alignment: .leading)
        }
        .sheet(isPresented: $showReview) {
            VStack(alignment: .leading, spacing: 15) {
                Text("Local selection").font(.title2.bold())
                Text(workspace.action.rawValue).font(.headline)
                Text(workspace.package?.app.identifier ?? "No package")
                Text(workspace.chosen?.name ?? "No device")
                Text("Route: " + (workspace.transport == .usb ? "USB" : "Wireless"))
                Text("This is not an authorized installation plan. No signing, device or account changes have been made.")
                    .foregroundStyle(.secondary)
                HStack { Spacer(); Button("Done") { showReview = false }.keyboardShortcut(.defaultAction) }
            }.padding(24).frame(minWidth: 440)
        }
    }

    private func status(_ text: String, done: Bool) -> some View {
        Label(text, systemImage: done ? "checkmark.circle.fill" : "lock")
            .foregroundStyle(done ? Color.teal : Color.secondary)
    }
}

@MainActor
private struct ActivityView: View {
    @ObservedObject var workspace: MacWorkspace

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("Renewal activity").font(.title.bold())
                    Spacer()
                    if workspace.loadingActivity { ProgressView().controlSize(.small) }
                    Button("Reload journal") { workspace.readActivity() }.disabled(workspace.loadingActivity)
                    Button("Rebuild schedule") { workspace.readActivity(rebuild: true) }.disabled(workspace.loadingActivity)
                }
                Text(workspace.activityMessage).foregroundStyle(.secondary)
                ForEach(workspace.jobs) { job in
                    GroupBox {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(workspace.renewalNames[job.app] ?? "App not in library").font(.headline)
                            Text(job.state.rawValue.capitalized).foregroundStyle(.secondary)
                            Text("Due \(job.due.formatted(date: .abbreviated, time: .shortened))")
                            if let error = job.lastError { Text(error.message).foregroundStyle(.secondary) }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    }
                }
                Text("Rebuild uses the saved catalog only. No account or device access, signing, or automatic installation.")
                    .font(.callout).foregroundStyle(.secondary)
            }.padding(24).frame(maxWidth: 940, alignment: .leading)
        }
        .task { workspace.readActivity() }
    }
}
