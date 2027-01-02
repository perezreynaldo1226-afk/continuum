import ContinuumCore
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
                            Text("Signing and installation remain locked: exact Continuum entitlements and device/profile checks need qualification.")
                                .foregroundStyle(.secondary)
                        }
                        if busy { ProgressView() }
                        if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
            }.padding(24).frame(maxWidth: 940, alignment: .leading)
        }
        .onAppear { if let accountTeam = workspace.setupAccountTeam { team = accountTeam } }
        .onChange(of: workspace.setupAccountTeam) { value in
            team = value ?? ""
            workspace.bootstrapReview = nil
        }
        .onChange(of: team) { _ in workspace.bootstrapReview = nil }
        .onChange(of: identityID) { _ in workspace.bootstrapReview = nil }
        .onChange(of: workspace.selectedDevice) { _ in workspace.bootstrapReview = nil }
        .onChange(of: workspace.transport) { _ in workspace.bootstrapReview = nil }
    }

    private func matches(_ review: MacBootstrapReview) -> Bool {
        review.pin == workspace.bundledPhone?.pin && review.team == team &&
        review.identity == identity && review.device == workspace.chosen?.id && workspace.transport == .usb
    }

    private func discoverIdentities() {
        busy = true; identities = []; identityID = nil; workspace.bootstrapReview = nil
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
        busy = true; message = ""; workspace.bootstrapReview = nil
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
