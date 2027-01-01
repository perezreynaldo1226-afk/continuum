import AppKit
import MacUpdateLab
import MacSigningAdapter
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct UpdateLabView: View {
    @ObservedObject var workspace: MacWorkspace
    @State private var original: URL?
    @State private var update: URL?
    @State private var running = false
    @State private var result: SentinelUpdateLabResult?
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Sentinel update lab").font(.title.bold())
                Text("Rehearse an update using two real unsigned Sentinel IPAs. The keys, catalog and prior installation are disposable fixtures. No Apple account, device, app signing or network access is used.")
                    .foregroundStyle(.secondary)
                GroupBox("Fixture packages") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Button("Choose 1.0 IPA") { original = choose(); result = nil; workspace.fixtureUpdateInputs = nil; error = nil }
                            Text(original?.lastPathComponent ?? "Not selected").foregroundStyle(.secondary)
                        }
                        HStack {
                            Button("Choose 1.1 IPA") { update = choose(); result = nil; workspace.fixtureUpdateInputs = nil; error = nil }
                            Text(update?.lastPathComponent ?? "Not selected").foregroundStyle(.secondary)
                        }
                        Button("Run offline update rehearsal", action: run)
                            .buttonStyle(.borderedProminent)
                            .disabled(original == nil || update == nil || running)
                    }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                }.disabled(running)
                if running { ProgressView("Inspecting, verifying and preparing…") }
                if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                if let result {
                    GroupBox("Rehearsal result") {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("Publisher metadata and IPA digest verified", systemImage: "checkmark.circle")
                            Label("Original logical app and planned installed identifier retained", systemImage: "checkmark.circle")
                            Text("\(result.versionBefore) → \(result.versionAfter)").font(.title2)
                            Text(result.stableIdentifier).font(.caption.monospaced()).textSelection(.enabled)
                            Text("Update SHA-256: \(result.candidateDigest.sha256)").font(.caption.monospaced()).textSelection(.enabled)
                            ForEach(result.authenticatedNotes, id: \.self) { Text($0) }
                            Text("For a physical trial, choose this same 1.1 IPA in Signing, sign with the existing Sentinel profile, then review the fixture update. Lab keys are disposable; this is not a production release authorization.")
                                .font(.callout).foregroundStyle(.secondary)
                            Label("Not dispatched — actual data preservation is not proven", systemImage: "info.circle")
                                .foregroundStyle(.secondary)
                        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func choose() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func run() {
        guard let original, let update, !running else { return }
        running = true
        error = nil
        result = nil
        workspace.fixtureUpdateInputs = nil
        Task {
            defer { running = false }
            do {
                let checked = try await Task.detached(priority: .userInitiated) {
                    try await SentinelUpdateLab.run(original: original, update: update)
                }.value
                result = checked
                workspace.fixtureUpdateInputs = MacFixtureUpdateInputs(original: checked.originalDigest, candidate: checked.candidateDigest)
            } catch {
                self.error = "Rehearsal refused: \(String(describing: error))"
            }
        }
    }
}
