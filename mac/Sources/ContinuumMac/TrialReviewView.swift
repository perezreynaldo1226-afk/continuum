import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ContinuumMacCore

// This screen is deliberately report-only. Selecting files, generating a
// challenge and comparing a controlled app's export do not touch a device.
struct TrialReviewView: View {
    @State private var session = TrialReviewSession()
    @State private var report: Data?
    @State private var executable: Data?
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var confirmForget = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Device trial").font(.title.bold())
                Text("Compare files exported by the separate Continuum Device Trial app. This does not install, pair, sign or contact Apple.")
                    .foregroundStyle(.secondary)
                GroupBox("Expected package") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(session.selected.map { "Version \($0.version) (\($0.build))" } ?? "No trial IPA selected")
                                .font(.headline)
                            Spacer()
                            Button("Choose trial IPA…") { choosePackage() }.disabled(busy)
                        }
                        if let selected = session.selected {
                            fingerprint("Package SHA-256", selected.packageSHA256)
                            fingerprint("Embedded profile SHA-256", selected.profileSHA256)
                        }
                    }.padding(8)
                }
                GroupBox("One-time challenge") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Enter this challenge in the trial app after it launches.")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("New challenge") {
                                clearFiles()
                                do { try session.newChallenge(); errorMessage = nil }
                                catch { errorMessage = "Select a trial IPA first." }
                            }.disabled(busy || session.selected == nil)
                        }
                        if let challenge = session.activeChallenge {
                            HStack {
                                Text(challenge).font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled)
                                    .accessibilityLabel("One-time challenge")
                                Spacer()
                                Button("Copy") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(challenge, forType: .string)
                                }
                            }
                        }
                    }.padding(8)
                }
                GroupBox("Returned files") {
                    VStack(alignment: .leading, spacing: 12) {
                        fileRow("Report JSON", ready: report != nil) {
                            chooseExport(reportFile: true)
                        }
                        Divider()
                        fileRow("Executable snapshot", ready: executable != nil) {
                            chooseExport(reportFile: false)
                        }
                        Button("Compare report") { compare() }
                            .buttonStyle(.borderedProminent)
                            .disabled(busy || session.activeChallenge == nil || report == nil || executable == nil)
                        if busy { ProgressView().controlSize(.small) }
                        if let message = errorMessage {
                            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                                .accessibilityIdentifier("trialError")
                        }
                    }.padding(8)
                }
                GroupBox("Data continuity") {
                    VStack(alignment: .leading, spacing: 10) {
                        if let comparison = session.comparison {
                            Label(words(comparison), systemImage: "checkmark.circle").foregroundStyle(.secondary)
                                .accessibilityIdentifier("trialComparison")
                        }
                        HStack {
                            Text(session.baselineSummary == nil ? "No baseline recorded" : "Baseline retained for this window")
                                .font(.headline)
                            Spacer()
                            Button("Forget baseline…", role: .destructive) { confirmForget = true }
                                .disabled(busy || session.baselineSummary == nil)
                        }
                        if let baseline = session.baselineSummary {
                            fingerprint("Baseline package", baseline.packageSHA256)
                            fingerprint("Baseline profile", baseline.profileSHA256)
                        }
                        Text("A matching data sentinel is evidence for one test datum only. This screen does not establish route, device identity, Apple profile trust, expiry extension, or whole-app data preservation. Closing the window loses the comparison baseline.")
                            .font(.callout).foregroundStyle(.secondary)
                    }.padding(8)
                }
            }.padding(24).frame(maxWidth: 940, alignment: .leading)
        }
        .confirmationDialog("Forget the local comparison baseline?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget baseline", role: .destructive) { session.forgetBaseline(); clearFiles(); errorMessage = nil }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This only clears the in-memory test comparison. No device data or files will be removed.")
        }
    }

    private func fingerprint(_ label: String, _ hash: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(hash).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
        }
    }

    private func fileRow(_ label: String, ready: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                Text(ready ? "Selected" : "Not selected").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Choose…", action: action).disabled(busy || session.activeChallenge == nil)
        }
    }

    private func clearFiles() { report = nil; executable = nil }

    private func pick(_ type: UTType?) -> URL? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if let type { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    private func choosePackage() {
        guard let url = pick(UTType(filenameExtension: "ipa")) else { return }
        clearFiles(); errorMessage = nil; busy = true
        let previous = session
        Task {
            let output = await Task.detached {
                var next = previous
                do {
                    let bytes = try TrialReviewSession.readSelectedFile(url)
                    try next.select(candidate: bytes)
                    return (next, true)
                } catch {
                    // Even a failed file read must invalidate the old selection.
                    try? next.select(candidate: Data())
                    return (next, false)
                }
            }.value
            session = output.0
            if !output.1 { errorMessage = "The selected IPA could not be read as the same-version disposable Device Trial package." }
            busy = false
        }
    }

    private func chooseExport(reportFile: Bool) {
        guard let url = pick(reportFile ? .json : nil) else { return }
        if reportFile { report = nil } else { executable = nil }
        busy = true; errorMessage = nil
        Task {
            let bytes = await Task.detached {
                try? TrialReviewSession.readSelectedFile(url, maximum: reportFile ? 16 * 1024 : SigningRehearsal.largest)
            }.value
            if reportFile { report = bytes } else { executable = bytes }
            if bytes == nil { errorMessage = "The selected file was unreadable or exceeded the trial limit." }
            busy = false
        }
    }

    private func compare() {
        guard let report, let executable else { return }
        busy = true; errorMessage = nil
        let previous = session
        Task {
            let outcome = await Task.detached {
                var next = previous
                do {
                    try next.compare(report: report, executable: executable)
                    return (next, Optional<String>.none)
                } catch let problem as DeviceTrialReportProblem {
                    return (next, Self.words(problem))
                } catch {
                    return (next, "Comparison refused. Generate a new challenge and check the selected files.")
                }
            }.value
            session = outcome.0
            errorMessage = outcome.1
            clearFiles()
            busy = false
        }
    }

    private func words(_ value: TrialComparison) -> String {
        switch value {
        case .firstSample: "Expected code and profile matched; initial data sentinel recorded."
        case .sameCandidateAndSentinel: "Same candidate and test datum matched."
        case .changedPackageSameProfile: "Changed package, same profile and test datum matched."
        case .changedProfileSameSentinel: "Changed profile and original test datum matched."
        }
    }

    private nonisolated static func words(_ problem: DeviceTrialReportProblem) -> String {
        switch problem {
        case .wrongChallenge: "The report does not match this one-time challenge."
        case .wrongCode: "The returned executable does not match the selected package."
        case .wrongProfile: "The profile fingerprint differs from the selected package."
        case .dataChanged: "The original test datum did not survive. Do not mark this refresh successful."
        case .wrongIdentity: "The reported app identifier, version or build differs."
        default: "The report or expected package could not be verified."
        }
    }
}
