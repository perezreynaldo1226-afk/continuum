import AppKit
import ContinuumCore
import MacSigningAdapter
import SigningEngine
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct SigningView: View {
    @ObservedObject var workspace: MacWorkspace
    @State private var identities: [LocalSigningIdentity] = []
    @State private var selectedID: String?
    @State private var profile: Profile?
    @State private var review: MacSigningReview?
    @State private var prepared: UnsignedPreparationResult?
    @State private var signed: MacSignedFixture?
    @State private var busy = false
    @State private var identityStatus = "Not checked"
    @State private var error: String?

    private var selected: LocalSigningIdentity? { identities.first { $0.id == selectedID } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Signing").font(.title.bold())
                GroupBox("Package") {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(workspace.package?.name ?? "No package selected").font(.headline)
                            Text(workspace.package?.app.identifier ?? "Choose the original Sentinel IPA in Overview or here.")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if workspace.reading { ProgressView().controlSize(.small) }
                        Button("Choose IPA…") { workspace.choosePackage() }.disabled(busy || workspace.reading)
                    }.padding(8)
                }
                GroupBox("Local development identity") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(identityStatus).foregroundStyle(.secondary)
                            Spacer()
                            if busy { ProgressView().controlSize(.small) }
                            Button("Check local identities") { discover() }.disabled(busy)
                        }
                        Picker("Certificate", selection: $selectedID) {
                            Text("Select a development certificate").tag(Optional<String>.none)
                            ForEach(identities) { identity in
                                Text(identity.label + " · " + String(identity.id.prefix(8))).tag(Optional(identity.id))
                            }
                        }.disabled(busy || identities.isEmpty)
                        Text("Existing local identities only. No certificate is created, revoked or exported.")
                            .font(.callout).foregroundStyle(.secondary)
                    }.padding(8)
                }
                GroupBox("Provisioning profile") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(profile?.metadata.applicationIdentifier ?? "No profile selected").textSelection(.enabled)
                            Spacer()
                            Button("Choose profile…") { chooseProfile() }.disabled(busy)
                        }
                        if let profile {
                            Text("Team: \(profile.metadata.team) · Expires \(profile.metadata.expiresAt.formatted(date: .abbreviated, time: .shortened))")
                            Text("Registered devices: \(profile.metadata.deviceCount)").foregroundStyle(.secondary)
                            Text("CMS checked by the existing reader; authoritative Apple trust and target membership are not yet qualified.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }.padding(8)
                }
                GroupBox("Signing review") {
                    VStack(alignment: .leading, spacing: 10) {
                        Button("Match signing inputs") { makeReview() }
                            .disabled(busy || workspace.package == nil || selected == nil || profile == nil)
                        if let review {
                            Label("Exact profile identifier and certificate match", systemImage: "checkmark.circle")
                                .foregroundStyle(.teal)
                            Text(review.part.installedIdentifier).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            Button("Prepare unsigned Sentinel") { prepare() }
                                .disabled(busy || workspace.packageURL == nil || workspace.package?.digest != review.source)
                            Button("Sign Sentinel…") { sign() }
                                .disabled(busy || workspace.packageURL == nil || workspace.package?.digest != review.source)
                        }
                        if let prepared {
                            Label("Unsigned preparation read back successfully", systemImage: "checkmark.circle.fill").foregroundStyle(.teal)
                            Text(prepared.installedIdentifier)
                            Text("Removed signature files: \(prepared.removedSignatureFiles). Temporary preparation was discarded.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        if let signed {
                            Label("Signed archive passed local readback", systemImage: "checkmark.circle.fill").foregroundStyle(.teal)
                            Text(signed.package.path).textSelection(.enabled)
                            Text(signed.digest.sha256).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([signed.package])
                            }
                        }
                        if let error {
                            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                        }
                        Divider()
                        Text("Signing uses your existing local key and selected profile. Nothing is installed, and device acceptance is not yet proven.")
                            .font(.callout).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
            }.padding(24).frame(maxWidth: 940, alignment: .leading)
        }
        .onChange(of: selectedID) { _ in clearReview() }
        .onChange(of: workspace.package?.digest) { _ in clearReview() }
    }

    private func clearReview() {
        review = nil
        prepared = nil
        signed = nil
        error = nil
    }

    private func discover() {
        clearReview()
        selectedID = nil
        identities = []
        busy = true
        Task {
            defer { busy = false }
            do {
                identities = try await Task.detached(priority: .utility) { try LocalSigningInventory.list() }.value
                identityStatus = identities.isEmpty ? "No valid local signing identities reported." : "\(identities.count) local signing identity candidate(s)."
            } catch {
                identityStatus = "Local identity check failed."
                self.error = (error as? EngineError)?.message ?? "The signing identity list could not be read."
            }
        }
    }

    private func chooseProfile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "mobileprovision") ?? .data]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        clearReview()
        profile = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                profile = try await Task.detached(priority: .utility) { try MacSigningWorkflow.loadProfile(url) }.value
            } catch {
                self.error = (error as? EngineError)?.message ?? "The selected profile could not be read."
            }
        }
    }

    private func makeReview() {
        clearReview()
        guard let report = workspace.package, let selected, let profile else { return }
        do { review = try MacSigningWorkflow.review(report: report, identity: selected, profile: profile) }
        catch { self.error = (error as? EngineError)?.message ?? "Signing inputs do not match." }
    }

    private func prepare() {
        guard let review, let url = workspace.packageURL else { return }
        prepared = nil
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let result = try await Task.detached(priority: .userInitiated) { try MacSigningWorkflow.prepare(source: url, review: review) }.value
                guard workspace.package?.digest == result.source, self.review?.source == result.source else { return }
                prepared = result
            } catch {
                self.error = (error as? EngineError)?.message ?? "Unsigned preparation failed."
            }
        }
    }

    private func sign() {
        guard let review, let url = workspace.packageURL, workspace.package?.digest == review.source else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose output folder"
        guard panel.runModal() == .OK, let output = panel.url else { return }

        let confirmation = NSAlert()
        confirmation.messageText = "Sign this Sentinel fixture?"
        confirmation.informativeText = """
        Identifier: \(review.part.installedIdentifier)
        Certificate: \(review.identity.label)
        Output: \(output.path)
        This uses the existing local private key and selected profile. It does not create credentials, install an app or contact your Apple account.
        """
        confirmation.addButton(withTitle: "Sign Sentinel")
        confirmation.addButton(withTitle: "Cancel")
        guard confirmation.runModal() == .alertFirstButtonReturn else { return }

        signed = nil
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try MacSigningWorkflow.sign(source: url, review: review, outputDirectory: output)
                }.value
                signed = result
            } catch {
                self.error = (error as? EngineError)?.message ?? "Local signing or signed-archive verification failed."
            }
        }
    }
}
