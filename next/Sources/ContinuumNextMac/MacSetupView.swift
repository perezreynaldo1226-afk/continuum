import AppKit
import ContinuumCore
import UniformTypeIdentifiers
import MacSigningAdapter
import SwiftUI

@MainActor
struct MacSetupView: View {
    @ObservedObject var workspace: MacWorkspace
    @State private var identities: [LocalSigningIdentity] = []
    @State private var identityID: String?
    @State private var team = ""
    @State private var busy = false
    @State private var message = ""
    @State private var signedArtifact: MacBootstrapSignedArtifact?
    @State private var installReview: MacBootstrapInstallReview?
    @State private var confirmSign = false
    @State private var slotAttestation = ""
    @State private var installConsent = ""
    @State private var installAttempted = false

    private var identity: LocalSigningIdentity? { identities.first { $0.id == identityID } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Set up Continuum").font(.largeTitle.bold())
                GroupBox("Included iPhone app") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(workspace.bundledPhoneStatus)
                        if let artifact = workspace.bundledPhone {
                            Text("Version \(artifact.pin.version) · build \(artifact.pin.build)")
                            Button("Inspect included app") { workspace.inspectBundledPhone() }.disabled(workspace.reading || busy)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
                GroupBox("iPhone or iPad") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(workspace.inventoryMessage).foregroundStyle(.secondary)
                        Button("Find connected devices") {
                            workspace.transport = .usb
                            workspace.discover()
                        }.disabled(workspace.scanning || busy)
                        Picker("USB device", selection: $workspace.selectedDevice) {
                            Text("Select device").tag(Optional<DeviceRecord.ID>.none)
                            ForEach(workspace.records.filter { $0.transports == [.usb] }) { device in
                                Text(device.name).tag(Optional(device.id))
                            }
                        }.disabled(workspace.scanning || busy || workspace.transport != .usb)
                        Text("First setup requires a cable and an already trusted device. Discovery does not prove install readiness.")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(8)
                }
                GroupBox("Signing") {
                    VStack(alignment: .leading, spacing: 8) {
                        Button("Check existing development identities") { discoverIdentities() }.disabled(busy)
                        Picker("Identity", selection: $identityID) {
                            Text("Select identity").tag(String?.none)
                            ForEach(identities) { item in Text(item.label).tag(Optional(item.id)) }
                        }.disabled(busy)
                        if let accountTeam = workspace.setupAccountTeam {
                            LabeledContent("Account team", value: accountTeam)
                        } else {
                            Button("Choose team in Account") { workspace.selectedTab = .account }
                            TextField("Team ID for offline preview", text: $team).disabled(busy)
                        }
                        Text("No certificate is created or revoked. The team and identity still require account/profile verification.")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(8)
                }
                GroupBox("Preparation") {
                    VStack(alignment: .leading, spacing: 8) {
                        Button("Prepare unsigned Continuum") { prepare() }
                            .disabled(busy || workspace.bundledPhone == nil || identity == nil ||
                                      workspace.chosen?.transports != [.usb] || team.isEmpty)
                        if let result = workspace.bootstrapReview, matches(result) {
                            Label("Unsigned package prepared and checked", systemImage: "checkmark.circle").foregroundStyle(.teal)
                            ForEach(result.parts, id: \.path) { Text($0.installedIdentifier).font(.system(.caption, design: .monospaced)) }
                            Button("Check App IDs in Account") { workspace.selectedTab = .account }
                            #if CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL
                            #if CONTINUUM_ENABLE_MAC_ACCOUNT_TRIAL
                            Button("Get Continuum profile from Account") { workspace.selectedTab = .account }
                                .disabled(busy || !result.pin.hostedGroupContract)
                            #endif
                            Button("Check previous install attempt") { observePreviousInstall(result) }.disabled(busy)
                            Button("Restore saved profile") { restoreProfile(result) }.disabled(busy || !result.pin.hostedGroupContract)
                            Button("Choose existing Continuum profile for review…") { chooseSigningProfile(result) }.disabled(busy || !result.pin.hostedGroupContract)
                            if !result.pin.hostedGroupContract {
                                Text("This pinned source does not declare the reviewed 17-group template. Signing unavailable.")
                            }
                            if let review = workspace.bootstrapSigningReview, matches(review.plan) {
                                Text("Profile and development identity matched · \(review.entitlementCount) concrete keychain groups")
                                Button("Refresh local profile review") { refreshProfile(review) }.disabled(busy)
                                Button("Sign reviewed Continuum…") { confirmSign = true }.disabled(busy)
                            }
                            if let signed = signedArtifact, matches(signed.review.plan) {
                                Text("Signed archive passed local readback.")
                                Button("Check first-install target") { checkInstall(signed) }.disabled(busy)
                            }
                            if let observed = installReview {
                                Text("Fresh target observed for \(observed.identifier).")
                                #if CONTINUUM_ENABLE_BOOTSTRAP_INSTALL_TRIAL && CONTINUUM_ENABLE_BOOTSTRAP_OWNER_SLOT_TRIAL
                                if let signed = signedArtifact, matches(signed.review.plan), !installAttempted {
                                    Text("Only for an approved physical trial. Continuum cannot determine active app slots from App ID capacity or device inventory. Independently verify that this iPhone has a free development app slot. If unknown, stop.")
                                        .font(.caption).foregroundStyle(.secondary)
                                    TextField("Type SLOT VERIFIED after independent verification", text: $slotAttestation)
                                        .disabled(busy)
                                    TextField("Type INSTALL CONTINUUM to authorize this install", text: $installConsent)
                                        .disabled(busy)
                                    Button("Install Continuum once on selected USB device") { installOnce(signed, observed) }
                                        .disabled(busy || slotAttestation != "SLOT VERIFIED" || installConsent != "INSTALL CONTINUUM")
                                }
                                #else
                                Text("Installation locked until independent slot verification and the supervised physical trial are approved.")
                                    .font(.caption).foregroundStyle(.secondary)
                                #endif
                            }
                            #else
                            Text("Signing remains locked until the explicit Continuum signing trial is qualified.")
                                .foregroundStyle(.secondary)
                            #endif
                        }
                        if busy { ProgressView() }
                        if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
            }.padding(24).frame(maxWidth: 940, alignment: .leading)
        }
        .onAppear {
            if let accountTeam = workspace.setupAccountTeam { team = accountTeam }
        }
        .onChange(of: workspace.setupAccountTeam) { value in
            team = value ?? ""
            workspace.bootstrapReview = nil
        }
        .onChange(of: team) { _ in invalidateSigning(); workspace.bootstrapReview = nil }
        .onChange(of: identityID) { _ in invalidateSigning(); workspace.bootstrapReview = nil }
        .onChange(of: workspace.selectedDevice) { _ in invalidateSigning(); workspace.bootstrapReview = nil }
        .onChange(of: workspace.transport) { _ in invalidateSigning(); workspace.bootstrapReview = nil }
        .confirmationDialog("Sign Continuum with the reviewed existing identity?", isPresented: $confirmSign) {
            Button("Sign") { signReviewed() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Creates a signed archive only. No installation, certificate or App ID changes.") }
    }

    private func invalidateSigning() {
        workspace.bootstrapSigningReview = nil; signedArtifact = nil; installReview = nil; confirmSign = false
        slotAttestation = ""; installConsent = ""
    }

    private func observePreviousInstall(_ plan: MacBootstrapReview) {
        #if CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL
        guard !busy, matches(plan) else { return }
        busy = true; message = ""
        Task {
            defer { busy = false }
            do {
                let status = try await MacBootstrapSigning.observeReservedInstall(plan: plan)
                guard matches(plan) else { return }
                message = status
            } catch { message = "Previous install outcome could not be checked. Do not retry an uncertain attempt." }
        }
        #endif
    }

    private func restoreProfile(_ plan: MacBootstrapReview) {
        #if CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL
        guard !busy, matches(plan) else { return }
        invalidateSigning(); busy = true; message = ""
        Task {
            defer { busy = false }
            do {
                let recovered = try await Task.detached(priority: .utility) {
                    try MacBootstrapRecovery.restore(plan: plan, directory: MacBootstrapRecovery.directory())
                }.value
                guard matches(plan) else { return }
                guard let recovered else {
                    message = "No saved profile for this exact build, certificate and device. Check Account recovery."
                    return
                }
                workspace.bootstrapSigningReview = recovered
                message = "Saved profile reverified. No Apple request was made."
            } catch { message = "Saved profile could not be reverified; no Apple request was made." }
        }
        #endif
    }

    private func chooseSigningProfile(_ plan: MacBootstrapReview) {
        #if CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL
        guard !busy, matches(plan) else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "mobileprovision") ?? .data]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        invalidateSigning(); busy = true; message = ""
        Task {
            defer { busy = false }
            do {
                let review = try await Task.detached(priority: .utility) {
                    try MacBootstrapSigning.review(plan: plan, profileFile: url)
                }.value
                guard matches(review.plan) else { message = "Selection changed; review again."; return }
                workspace.bootstrapSigningReview = review
            } catch { message = "Profile, certificate, entitlements or first-install target could not be verified." }
        }
        #endif
    }

    private func refreshProfile(_ previous: MacBootstrapSigningReview) {
        #if CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL
        guard !busy, matches(previous.plan) else { return }
        busy = true; message = ""; workspace.bootstrapSigningReview = nil
        Task {
            defer { busy = false }
            do {
                let renewed = try await Task.detached(priority: .utility) {
                    try MacBootstrapSigning.review(plan: previous.plan, profileBytes: previous.profile.data)
                }.value
                guard matches(renewed.plan) else { return }
                workspace.bootstrapSigningReview = renewed
                message = "Local review refreshed. No Apple request was made."
            } catch { message = "The existing profile could not be reverified." }
        }
        #endif
    }

    private func signReviewed() {
        #if CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL
        guard let review = workspace.bootstrapSigningReview, matches(review.plan), !busy,
              let resources = Bundle.main.resourceURL else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        busy = true; signedArtifact = nil; installReview = nil; message = ""
        slotAttestation = ""; installConsent = ""
        Task {
            defer { busy = false }
            do {
                let signed = try await Task.detached(priority: .userInitiated) {
                    try MacBootstrapSigning.sign(resources: resources, review: review, outputDirectory: directory, ownerConfirmed: true)
                }.value
                guard matches(signed.review.plan) else {
                    message = "Archive created for the previous review; current selection changed. Do not install it."
                    return
                }
                signedArtifact = signed
            } catch { message = "Signing refused or failed local readback. Nothing was installed." }
        }
        #endif
    }

    private func checkInstall(_ signed: MacBootstrapSignedArtifact) {
        #if CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL
        guard !busy, matches(signed.review.plan) else { return }
        busy = true; installReview = nil; message = ""
        slotAttestation = ""; installConsent = ""
        Task {
            defer { busy = false }
            do {
                let checked = try await Task.detached(priority: .utility) {
                    try MacBootstrapSigning.reviewInstall(signed)
                }.value
                guard matches(signed.review.plan) else { message = "Selection changed."; return }
                installReview = checked
            } catch { message = "Fresh install target or signed archive could not be verified." }
        }
        #endif
    }

    private func installOnce(_ signed: MacBootstrapSignedArtifact, _ checked: MacBootstrapInstallReview) {
        #if CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL && CONTINUUM_ENABLE_BOOTSTRAP_INSTALL_TRIAL && CONTINUUM_ENABLE_BOOTSTRAP_OWNER_SLOT_TRIAL
        guard !busy, !installAttempted, matches(signed.review.plan),
              workspace.bootstrapReview.map({ MacBootstrapProvisioning.samePlan($0, signed.review.plan) }) == true,
              slotAttestation == "SLOT VERIFIED", installConsent == "INSTALL CONTINUUM" else { return }
        let slot = slotAttestation, consent = installConsent
        busy = true; installAttempted = true; installReview = nil
        slotAttestation = ""; installConsent = ""; message = ""
        Task {
            defer { busy = false }
            do {
                let result = try await MacBootstrapSigning.installWithOwnerSlotAttestation(signed, reviewed: checked,
                    slotAttestation: slot, typedConsent: consent)
                message = MacBootstrapSigning.installObservationMessage(result, expected: checked)
            } catch {
                message = "Install was refused or its outcome is unknown. Do not retry or remove an app; check the device first."
            }
        }
        #endif
    }

    private func matches(_ review: MacBootstrapReview) -> Bool {
        review.pin == workspace.bundledPhone?.pin && review.team == team &&
        review.identity == identity && review.device == workspace.chosen?.id && workspace.transport == .usb
    }

    private func discoverIdentities() {
        busy = true; invalidateSigning(); identities = []; identityID = nil; workspace.bootstrapReview = nil
        Task {
            defer { busy = false }
            do {
                identities = try await Task.detached(priority: .utility) {
                    try LocalSigningInventory.list().filter { $0.label.hasPrefix("Apple Development:") || $0.label.hasPrefix("iPhone Developer:") }
                }.value
                message = identities.isEmpty ? "No local development identity reported." : ""
            } catch { message = "Could not read local identities." }
        }
    }

    private func prepare() {
        guard let resources = Bundle.main.resourceURL, let pin = BundledPhoneBuildPin.expected,
              let device = workspace.chosen, let identity, !busy else { return }
        let team = self.team
        busy = true; invalidateSigning(); message = ""; workspace.bootstrapReview = nil
        Task {
            defer { busy = false }
            do {
                let result = try await Task.detached(priority: .utility) {
                    try MacBootstrapWorkflow.prepare(resources: resources, pin: pin, team: team, identity: identity, device: device)
                }.value
                guard matches(result) else { message = "Selection changed; prepare again."; return }
                workspace.bootstrapReview = result
            } catch { message = "Unsigned preparation refused. Recheck included payload, identity, team and device." }
        }
    }
}
