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
    @State private var trial: MacDeviceTrialReview?
    @State private var trialResult: MacDeviceTrialResult?
    @State private var renewal: MacWirelessRenewalReview?
    @State private var renewalResult: MacDeviceTrialResult?
    @State private var renewalEvidence: MacWirelessRenewalEvidence?
    @State private var updateTrial: MacFixtureUpdateReview?
    @State private var updateResult: MacDeviceTrialResult?
    @State private var updateEvidence: MacVerifiedFixtureInstallation?
    @State private var fixtureStatus: String?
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
                        Text("Checking local identities does not create, revoke or export certificates.")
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
                        #if CONTINUUM_ENABLE_MAC_ACCOUNT_TRIAL
                        if let review, let device = workspace.chosen, workspace.package?.digest == review.source {
                            Button("Get renewed profile from Account…") {
                                workspace.accountRenewedProfile = nil
                                workspace.accountRenewalRequest = MacAccountRenewalRequest(review: review, device: device.id, transport: workspace.transport)
                                workspace.selectedTab = .account
                            }.disabled(busy)
                        }
                        if let received = workspace.accountRenewedProfile, let request = workspace.accountRenewalRequest {
                            Button("Use fetched profile") {
                                guard let report = workspace.package, report.digest == request.review.source,
                                      workspace.chosen?.id == request.device, workspace.transport == request.transport,
                                      let selected, selected == request.review.identity else {
                                    error = "Selection changed. Match the original signing inputs first."
                                    return
                                }
                                do {
                                    _ = try MacSigningWorkflow.review(report: report, identity: selected, profile: received)
                                    clearReview()
                                    profile = received
                                    workspace.accountRenewedProfile = nil
                                    workspace.accountRenewalRequest = nil
                                } catch { self.error = "Fetched profile does not match the selected signing inputs." }
                            }.disabled(busy)
                        }
                        #endif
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
                                .disabled(busy || workspace.packageURL == nil || workspace.package?.digest != review.source || workspace.chosen == nil)
                            if workspace.chosen == nil {
                                Text("Select a device and route in Install & refresh before signing.").font(.caption).foregroundStyle(.secondary)
                            }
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
                        if let signed, review != nil {
                            Divider()
                            Text("Supervised device trial").font(.headline)
                            Text(workspace.chosen?.name ?? "Select a device and candidate route in Install & refresh first.")
                                .foregroundStyle(.secondary)
                            Button("Check selected device and existing app") { checkTrial() }
                                .disabled(busy || workspace.chosen == nil)
                            if let trial {
                                Label("Selected device appears in the current profile", systemImage: "checkmark.circle")
                                Text(trial.existing == nil ? "Sentinel is not listed in the filtered inventory." : "Sentinel is already listed; fresh trial refused.")
                                Text("Candidate: \(signed.digest.sha256)").font(.caption).textSelection(.enabled)
                                Button("Run supervised fresh install…") { runTrial() }
                                    .disabled(busy || trial.existing != nil || trialResult != nil ||
                                              workspace.chosen?.id != trial.device.id || workspace.transport != trial.transport)
                                Text("For a wireless trial, disconnect all iOS USB cables. CoreDevice and USBMux are checked before and after; Xcode still manages the actual route. No automatic retry.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            if let trialResult {
                                Label(trialResult.toolReportedSuccess ? "Installer reported success" : "Installer outcome uncertain",
                                      systemImage: trialResult.toolReportedSuccess ? "checkmark.circle" : "exclamationmark.triangle")
                                if let app = trialResult.installedObservation {
                                    Text("Device inventory: \(app.identifier) · \(app.version ?? "unknown version")")
                                } else {
                                    Text("No matching installed-app observation available.")
                                }
                                Text(trialResult.observedRouteAfter ? "Selected route observed again after the command." : "Route after command unverified.")
                                Text("Independent installed signature, expiry and data continuity remain unverified. Do not retry without reconciliation.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        if review != nil {
                            Divider()
                            Text("Fixture readback").font(.headline)
                            Text("Open Sentinel on the iPhone before verifying. A confirmed fixture report can update its Library record and renewal schedule.")
                                .font(.callout).foregroundStyle(.secondary)
                            Button("Verify installed Sentinel") { verifyFixture() }
                                .disabled(busy || workspace.chosen == nil)
                            if let fixtureStatus { Text(fixtureStatus).font(.callout).foregroundStyle(.secondary) }
                            Divider()
                            fixtureUpdateSection
                            Divider()
                            Text("Wireless renewal trial").font(.headline)
                            Text("Choose Wireless in Install & refresh. Re-sign the same original Sentinel with a later-expiring profile, then keep the cable disconnected.")
                                .font(.callout).foregroundStyle(.secondary)
                            Button("Review wireless renewal") { checkRenewal() }
                                .disabled(busy || signed == nil || workspace.chosen == nil || workspace.transport != .network)
                            if let renewal {
                                Text("Current profile: \(renewal.oldProfileExpiry.formatted(date: .abbreviated, time: .shortened))")
                                Text("New profile: \(renewal.newProfileExpiry.formatted(date: .abbreviated, time: .shortened))")
                                Text("Effective expiry: \(renewal.newEffectiveExpiry.formatted(date: .abbreviated, time: .shortened))")
                                Text("Sentinel opens before renewal: \(renewal.previousOpens)")
                                Button("Renew Sentinel wirelessly…") { runRenewal() }
                                    .disabled(busy || renewalResult != nil || workspace.chosen?.id != renewal.device || workspace.transport != .network)
                            }
                            if let renewalResult {
                                Label(renewalResult.toolReportedSuccess ? "Installer reported success; awaiting Sentinel evidence" : "Installer outcome uncertain; do not retry",
                                      systemImage: renewalResult.toolReportedSuccess ? "checkmark.circle" : "exclamationmark.triangle")
                                Text("Open Sentinel on your iPhone, then verify below.")
                                    .foregroundStyle(.secondary)
                            }
                            Button("Verify renewed Sentinel") { verifyRenewal() }
                                .disabled(busy || workspace.chosen == nil || workspace.transport != .network)
                            if let evidence = renewalEvidence {
                                Label("Sentinel reports newer profile and preserved data", systemImage: "checkmark.circle.fill").foregroundStyle(.teal)
                                Text("Profile expires \(evidence.profileExpiry.formatted(date: .abbreviated, time: .shortened))")
                                Text("Effective expiry \(evidence.effectiveExpiry.formatted(date: .abbreviated, time: .shortened))")
                                Text("Open count: \(evidence.continuity.countBefore ?? 0) → \(evidence.continuity.countAfter)")
                                Text("Controlled fixture self-report, not a general signing or transport attestation.")
                                    .font(.caption).foregroundStyle(.secondary)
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
                IdentityHandoffView(workspace: workspace, controller: workspace.identityHandoff,
                                    signingReview: review, busy: $busy)
            }.padding(24).frame(maxWidth: 940, alignment: .leading)
        }
        .onChange(of: selectedID) { _ in clearReview() }
        .onChange(of: workspace.package?.digest) { _ in clearReview() }
        .onChange(of: workspace.selectedDevice) { _ in clearDeviceReview() }
        .onChange(of: workspace.transport) { _ in clearDeviceReview() }
        .onChange(of: workspace.fixtureUpdateInputs) { _ in updateTrial = nil; updateResult = nil; updateEvidence = nil }
    }

    private var fixtureUpdateSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Physical Sentinel update trial").font(.headline)
            Text("Run the offline Update Lab, then choose and sign that exact 1.1 IPA with the original Sentinel profile. Select USB or cable-free Wireless. This is a disposable fixture test, not a production publisher update.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Review fixture update") { checkUpdate() }
                .disabled(busy || signed == nil || workspace.chosen == nil ||
                          workspace.fixtureUpdateInputs?.candidate != signed?.source)
            if let updateTrial {
                Text("Version 1.0 → 1.1 · Existing identifier: \(updateTrial.identifier)")
                Text("Profile expiry unchanged: \(updateTrial.profileExpiry.formatted())")
                Text("Opens before update: \(updateTrial.previousOpens)")
                Button("Update Sentinel in place…") { runUpdate() }
                    .disabled(busy || updateResult != nil || workspace.chosen?.id != updateTrial.device ||
                              workspace.transport != updateTrial.transport || workspace.fixtureUpdateInputs != updateTrial.inputs)
            }
            if let updateResult {
                Label(updateResult.toolReportedSuccess ? "Installer reported success; awaiting Sentinel evidence" : "Installer outcome uncertain; do not retry",
                      systemImage: updateResult.toolReportedSuccess ? "checkmark.circle" : "exclamationmark.triangle")
                Text("Open Sentinel on the iPhone and then verify below. Do not uninstall.")
                    .foregroundStyle(.secondary)
            }
            Button("Verify updated Sentinel") { verifyUpdate() }
                .disabled(busy || workspace.chosen == nil)
            if updateEvidence != nil {
                Label("Sentinel 1.1 reports the same data token and an increased open count", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.teal)
                Text("Controlled fixture self-report, not independent installed-code attestation.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func clearReview() {
        review = nil
        prepared = nil
        signed = nil
        clearDeviceReview()
        error = nil
    }

    private func clearDeviceReview() {
        trial = nil
        trialResult = nil
        renewal = nil
        renewalResult = nil
        renewalEvidence = nil
        updateTrial = nil
        updateResult = nil
        updateEvidence = nil
        fixtureStatus = nil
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
        guard let review, let url = workspace.packageURL, workspace.package?.digest == review.source,
              let chosen = workspace.chosen else { return }
        let transport = workspace.transport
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
        Selected device: \(chosen.name)
        Output: \(output.path)
        This checks the selected device against the profile and uses the existing local private key. It does not create credentials, install an app or contact your Apple account.
        """
        confirmation.addButton(withTitle: "Sign Sentinel")
        confirmation.addButton(withTitle: "Cancel")
        guard confirmation.runModal() == .alertFirstButtonReturn else { return }

        signed = nil
        clearDeviceReview()
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try MacSigningWorkflow.sign(source: url, review: review, outputDirectory: output,
                                                device: chosen.id, transport: transport)
                }.value
                guard workspace.package?.digest == result.source, workspace.chosen?.id == result.device else { return }
                signed = result
            } catch {
                self.error = (error as? EngineError)?.message ?? "Local signing or signed-archive verification failed."
            }
        }
    }

    private func checkTrial() {
        guard let signed, let review, let chosen = workspace.chosen else { return }
        let transport = workspace.transport
        trial = nil
        trialResult = nil
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let result = try await MacSigningWorkflow.reviewDeviceTrial(signed: signed, review: review,
                                                                             device: chosen.id, transport: transport)
                guard workspace.chosen?.id == chosen.id, workspace.transport == transport,
                      self.signed?.digest == signed.digest else { return }
                trial = result
            } catch {
                self.error = (error as? EngineError)?.message ?? "The device trial review failed."
            }
        }
    }

    private func runTrial() {
        guard let signed, let review, let trial, trial.existing == nil,
              workspace.chosen?.id == trial.device.id, workspace.transport == trial.transport else { return }
        let alert = NSAlert()
        alert.messageText = "Install the disposable Sentinel fixture?"
        alert.informativeText = """
        Device: \(trial.device.name)
        App: \(trial.identifier)
        Observed candidate route: \(trial.transport == .usb ? "USB" : "Wireless")
        Xcode chooses the actual transport. Do not run any other installers during the trial. This is a one-shot install on the selected physical device, not an update or renewal. The operation may remain uncertain; no automatic retry.
        """
        alert.addButton(withTitle: "Install Sentinel")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                trialResult = try await MacSigningWorkflow.runDeviceTrial(signed: signed, review: review, trial: trial)
            } catch {
                self.error = (error as? EngineError)?.message ?? "The trial stopped. Check the device before trying anything else."
            }
        }
    }

    private func checkUpdate() {
        guard let signed, let review, let chosen = workspace.chosen,
              let inputs = workspace.fixtureUpdateInputs, inputs.candidate == signed.source else { return }
        let transport = workspace.transport
        updateTrial = nil
        updateResult = nil
        updateEvidence = nil
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let result = try await MacSigningWorkflow.reviewFixtureUpdate(signed: signed, review: review,
                    device: chosen.id, transport: transport, inputs: inputs)
                guard workspace.chosen?.id == chosen.id, workspace.transport == transport,
                      workspace.fixtureUpdateInputs == inputs, self.signed?.digest == signed.digest else { return }
                updateTrial = result
            } catch {
                self.error = (error as? EngineError)?.message ?? "Fixture update review failed."
            }
        }
    }

    private func runUpdate() {
        guard let signed, let review, let updateTrial, updateResult == nil,
              workspace.chosen?.id == updateTrial.device, workspace.transport == updateTrial.transport,
              workspace.fixtureUpdateInputs == updateTrial.inputs else { return }
        let alert = NSAlert()
        alert.messageText = "Update disposable Sentinel from 1.0 to 1.1?"
        alert.informativeText = """
        App: \(updateTrial.identifier)
        Route: \(updateTrial.transport == .usb ? "USB" : "Wireless (keep all iOS USB cables disconnected)")
        The existing signed app will be replaced in place using its unchanged profile and identifier, with no new App ID. Data preservation must be verified after opening Sentinel. Xcode manages the actual connection; no automatic retry or deletion.
        """
        alert.addButton(withTitle: "Update Sentinel")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                updateResult = try await MacSigningWorkflow.runFixtureUpdate(signed: signed, review: review, trial: updateTrial)
            } catch {
                self.error = (error as? EngineError)?.message ?? "Update stopped. Verify before doing anything else."
            }
        }
    }

    private func verifyUpdate() {
        guard let review, let chosen = workspace.chosen else { return }
        let transport = workspace.transport
        updateEvidence = nil
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let result = try await MacSigningWorkflow.verifyFixtureUpdate(review: review, device: chosen.id, transport: transport)
                guard workspace.chosen?.id == chosen.id, workspace.transport == transport,
                      self.review?.source == result.source else { return }
                updateEvidence = result
                fixtureStatus = await workspace.recordFixtureInstallation(result)
            } catch {
                self.error = (error as? EngineError)?.message ?? "Update evidence is not yet available."
            }
        }
    }

    private func checkRenewal() {
        guard let signed, let review, let chosen = workspace.chosen, workspace.transport == .network else { return }
        renewal = nil
        renewalResult = nil
        renewalEvidence = nil
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let result = try await MacSigningWorkflow.reviewWirelessRenewal(signed: signed, review: review, device: chosen.id)
                guard workspace.chosen?.id == chosen.id, workspace.transport == .network,
                      self.signed?.digest == signed.digest else { return }
                renewal = result
            } catch {
                self.error = (error as? EngineError)?.message ?? "Renewal review failed."
            }
        }
    }

    private func runRenewal() {
        guard let signed, let review, let renewal, workspace.chosen?.id == renewal.device,
              workspace.transport == .network else { return }
        let alert = NSAlert()
        alert.messageText = "Renew Sentinel in place?"
        alert.informativeText = """
        App: \(renewal.identifier)
        New profile expiration: \(renewal.newProfileExpiry.formatted())
        Keep all iOS USB cables disconnected. This replaces the existing disposable Sentinel in place with the same app identity. Data preservation is checked afterward, not guaranteed. Xcode manages the connection; no automatic retry.
        """
        alert.addButton(withTitle: "Renew Sentinel")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                renewalResult = try await MacSigningWorkflow.runWirelessRenewal(signed: signed, review: review, trial: renewal)
            } catch {
                self.error = (error as? EngineError)?.message ?? "Renewal stopped. Verify before doing anything else."
            }
        }
    }

    private func verifyRenewal() {
        guard let review, let chosen = workspace.chosen, workspace.transport == .network else { return }
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let result = try await MacSigningWorkflow.verifyWirelessRenewal(review: review, device: chosen.id)
                guard workspace.chosen?.id == chosen.id, workspace.transport == .network else { return }
                renewalEvidence = result
                fixtureStatus = await workspace.recordFixtureInstallation(result.verifiedInstallation)
            } catch {
                self.error = (error as? EngineError)?.message ?? "Renewal evidence is not yet available."
            }
        }
    }

    private func verifyFixture() {
        guard let review, let chosen = workspace.chosen else { return }
        let transport = workspace.transport
        fixtureStatus = nil
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let verified = try await MacSigningWorkflow.verifyFixtureInstallation(review: review,
                        device: chosen.id, transport: transport)
                guard workspace.chosen?.id == chosen.id, workspace.transport == transport,
                      self.review?.source == verified.source else { return }
                fixtureStatus = await workspace.recordFixtureInstallation(verified)
            } catch {
                self.error = (error as? EngineError)?.message ?? "The fixture evidence could not be verified."
            }
        }
    }
}
