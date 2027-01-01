import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ContinuumMacCore

// Native review controls. The only I/O is the explicitly chosen local file
// and host-only ListDevices probe; no Apple sign-in, pairing, signing or send.
struct InstallReviewView: View {
    @State private var draft = InstallReviewDraft()
    @State private var probe = USBMuxProbe()
    @State private var reading = false
    @State private var scanning = false
    @State private var packageError: String?
    @State private var routeStatus = "Not checked"
    @State private var showReview = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Install & refresh").font(.title.bold())
                Text("Prepare a local review. Installation and refresh are not enabled on real devices yet.")
                    .foregroundStyle(.secondary)
                Picker("Operation", selection: Binding(get: { draft.action }, set: { draft.selectAction($0) })) {
                    Text("Install an app").tag(InstallReviewDraft.Action.install)
                    Text("Refresh an app").tag(InstallReviewDraft.Action.refresh)
                }.pickerStyle(.segmented)
                GroupBox("Package") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(draft.candidate.map { $0.displayName ?? $0.appName } ?? "Choose an IPA")
                                .font(.headline)
                            Spacer()
                            if reading { ProgressView().controlSize(.small) }
                            Button("Choose IPA…") { choosePackage() }.disabled(reading)
                        }
                        if let item = draft.candidate {
                            Text(item.app.identifier).foregroundStyle(.secondary)
                            Text("Version \(item.app.version ?? "unknown") · Build \(item.app.build ?? "unknown")")
                            Text(PackageBox.claimed(item) + " (not verified)").font(.callout).foregroundStyle(.secondary)
                            Text(item.sha256).font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled).accessibilityLabel("Package SHA-256")
                            Text("Local archive checks passed; Apple signing and profiles are not verified.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        if let packageError {
                            Label(packageError, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
                GroupBox("Connection") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Transport", selection: Binding(get: { draft.route }, set: { draft.selectRoute($0) })) {
                            Text("USB").tag(InstallReviewDraft.Route.usb)
                            Text("Wireless").tag(InstallReviewDraft.Route.wireless)
                        }.pickerStyle(.segmented).disabled(scanning)
                        HStack {
                            Text(routeStatus).foregroundStyle(.secondary)
                            Spacer()
                            if scanning { ProgressView().controlSize(.small) }
                            Button("Check routes") { scan() }.disabled(scanning)
                        }
                        Picker("Device reference", selection: Binding(get: { draft.selectedReference }, set: { draft.selectDevice($0) })) {
                            Text("Select a device").tag(Optional<String>.none)
                            ForEach(draft.choices, id: \.reference) { item in
                                Text("Device \(item.reference.prefix(8))").tag(Optional(item.reference))
                            }
                        }.disabled(scanning || draft.choices.isEmpty)
                        Text("Only unambiguous local route advertisements can be selected. Wireless presence is not proof of Wi-Fi, pairing or device identity.")
                            .font(.callout).foregroundStyle(.secondary)
                    }.padding(8)
                }
                GroupBox("Readiness") {
                    VStack(alignment: .leading, spacing: 9) {
                        status("Local package inspected", done: draft.candidate != nil)
                        status("Route advertisement selected", done: draft.selectedReference != nil)
                        status("Apple signing and profile trust", done: false)
                        status("Authenticated device and exact route", done: false)
                        status("Verified upload and installed identity", done: false)
                        if draft.action == .refresh {
                            status("Existing app, expiry, backup and data verified", done: false)
                        }
                        Divider()
                        HStack {
                            Button("Review selection…") { showReview = true }
                                .disabled(!draft.canReviewLocalSelection || reading || scanning)
                            Spacer()
                            Label(draft.action == .install ? "Install locked" : "Refresh locked", systemImage: "lock")
                                .font(.headline).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
            }.padding(24).frame(maxWidth: 940, alignment: .leading)
        }
        .sheet(isPresented: $showReview) {
            VStack(alignment: .leading, spacing: 15) {
                Text("Local selection").font(.title2.bold())
                Text(draft.action == .install ? "Install" : "Refresh").font(.headline)
                Text(draft.candidate?.app.identifier ?? "No package")
                Text("Route: " + (draft.route == .usb ? "USB" : "Wireless"))
                Text(draft.selectedReference.map { "Device reference " + String($0.prefix(8)) } ?? "No device")
                Text("This is not an authorized installation plan. No account, phone, profile or app data has been changed.")
                    .foregroundStyle(.secondary)
                HStack { Spacer(); Button("Done") { showReview = false }.keyboardShortcut(.defaultAction) }
            }.padding(24).frame(minWidth: 440)
        }
    }

    private func status(_ text: String, done: Bool) -> some View {
        Label(text, systemImage: done ? "checkmark.circle.fill" : "lock")
            .foregroundStyle(done ? Color.teal : Color.secondary)
    }

    private func choosePackage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        reading = true
        packageError = nil
        draft.selectCandidate(nil)
        Task {
            let result = await Task.detached {
                Result { try PackageInspection.inspect(data: TrialReviewSession.readSelectedFile(url)) }
                    .mapError { ($0 as? PackageProblem) ?? .unreadable }
            }.value
            switch result {
            case let .success(item): draft.selectCandidate(item)
            case let .failure(problem): packageError = PackageBox.words(problem)
            }
            reading = false
        }
    }

    private func scan() {
        scanning = true
        draft.replacePresence([])
        routeStatus = "Checking local routes…"
        let selected = probe
        Task {
            let outcome = await Task.detached { selected.list() }.value
            switch outcome {
            case let .observed(rows):
                draft.replacePresence(rows)
                routeStatus = rows.isEmpty ? "No routes listed" : "\(rows.count) device references listed"
            case .unavailable: routeStatus = "Local multiplexer unavailable"
            case .timedOut: routeStatus = "Route check timed out"
            case .malformed: routeStatus = "Unqualified response"
            }
            scanning = false
        }
    }
}
