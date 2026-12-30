import SwiftUI

// Phase 5 simulator-only concept. No account, network, signing, install or device access.
// Signature readiness and an unresolved renewal operation are different facts.
enum ActivityReadiness: String {
    case ready, expired, unknown
    var wording: String {
        switch self {
        case .ready: return "Signature ready"
        case .expired: return "Renewal needed"
        case .unknown: return "Status unavailable"
        }
    }
    var symbol: String {
        switch self {
        case .ready: return "checkmark.circle"
        case .expired: return "clock.badge.exclamationmark"
        case .unknown: return "questionmark.circle"
        }
    }
}
struct ActivitySigningGroup: Identifiable {
    let id: String
    let title: String
    let count: Int
    let readiness: ActivityReadiness
    var unconfirmedRenewal = false
    var statusText: String { unconfirmedRenewal ? "Last renewal unconfirmed" : readiness.wording }
    var symbol: String { unconfirmedRenewal ? "exclamationmark.circle" : readiness.symbol }
}
enum ActivityFixture: String, CaseIterable, Identifiable {
    case healthy = "Healthy", sharedExpired = "Shared expired", ownExpired = "One app expired", unknown = "Status unknown", uncertain = "Outcome unclear"
    var id: String { rawValue }
    var groups: [ActivitySigningGroup] {
        let shared: ActivityReadiness = self == .sharedExpired ? .expired : (self == .unknown || self == .uncertain ? .unknown : .ready)
        return [.init(id: "shared", title: "Apps inside Continuum", count: 11, readiness: shared, unconfirmedRenewal: self == .uncertain),
                .init(id: "own", title: "Terminal", count: 1, readiness: self == .ownExpired ? .expired : .ready)]
    }
    var title: String {
        switch self {
        case .healthy: return "Everything is on track"
        case .sharedExpired: return "11 apps need renewal"
        case .ownExpired: return "Terminal needs renewal"
        case .unknown: return "Status couldn’t be checked"
        case .uncertain: return "Renewal outcome unknown"
        }
    }
    var explanation: String {
        switch self {
        case .healthy: return "12 app signatures are ready."
        case .sharedExpired: return "The apps that share Continuum need renewal."
        case .ownExpired: return "Terminal needs renewal. Your other 11 apps aren’t affected."
        case .unknown: return "Continuum couldn’t check the shared signature. It may still be valid."
        case .uncertain: return "We’re not sure your last renewal went through. Continuum won’t send it again until it has checked the outcome."
        }
    }
    var action: String {
        switch self {
        case .healthy: return "Signing details"
        case .sharedExpired: return "Review renewal for 11 apps…"
        case .ownExpired: return "Review Terminal renewal…"
        case .unknown: return "Check connection"
        case .uncertain: return "Check what happened"
        }
    }
    var recoveryExplanation: String {
        switch self {
        case .healthy: return "The shared and independent signing groups have ready signatures in this fixture. This does not verify actual app launches."
        case .sharedExpired, .ownExpired: return "Continuum would first check the current account, device, signing group and any pending requests. Renewal cannot start unless those checks pass and you approve the plan."
        case .unknown: return "Continuum would run read-only connection checks without signing in or asking Apple to change anything."
        case .uncertain: return "Continuum would inspect the recorded request and read back its outcome. It will not repeat a request whose outcome is unclear."
        }
    }
    static func initial(arguments: [String]) -> ActivityFixture {
        guard let i = arguments.firstIndex(of: "-fixture"), arguments.indices.contains(i + 1) else { return .healthy }
        return ActivityFixture(rawValue: arguments[i + 1]) ?? .healthy
    }
}
// Thread comes from Claude's pinned shared source, included separately by build.sh.
extension ActivitySigningGroup {
    var threadSegment: ThreadSegment {
        let state: ThreadReadiness
        switch readiness {
        case .ready: state = .ready
        case .expired: state = .expired
        case .unknown: state = .unknown
        }
        return ThreadSegment(id: id, name: title, apps: count, readiness: state, unconfirmed: unconfirmedRenewal)
    }
}
struct ActivityGroupStatusRows: View {
    let groups: [ActivitySigningGroup]
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(groups) { group in
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: group.symbol).font(.title3).foregroundStyle(.primary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(group.title).font(.body.weight(.medium))
                        Text("\(group.count) \(group.count == 1 ? "app" : "apps") · \(group.statusText)")
                            .font(.subheadline)
                    }
                    Spacer(minLength: 0)
                }.accessibilityElement(children: .combine)
                if group.id != groups.last?.id { Divider() }
            }
        }
    }
}
struct ActivityStudy: View {
    #if CONTINUUM_INTEGRATED
    @EnvironmentObject private var world: ContinuumWorld
    @State private var focusedGroup: String?
    private var fixture: ActivityFixture { ActivityFixture(rawValue:world.scenario.rawValue) ?? .unknown }
    private var groups: [ActivitySigningGroup] {
        world.groups.map { group in
            ActivitySigningGroup(id:group.id,title:group.title,count:world.apps(in:group.id).count,
                readiness:group.readiness == .ready ? .ready : group.readiness == .expired ? .expired : .unknown,
                unconfirmedRenewal:group.unconfirmed)
        }
    }
    private func receiveFocus() {
        guard world.tab == .activity, case let .signingGroup(id)? = world.focus,
              world.group(id) != nil else { return }
        focusedGroup = id
        detail = true
        world.settle()
    }
    #else
    @State private var fixture: ActivityFixture = ActivityFixture.initial(arguments: CommandLine.arguments)
    private var groups: [ActivitySigningGroup] { fixture.groups }
    #endif
    @State private var detail = false
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text("Activity").font(.system(.largeTitle, design: .rounded).weight(.bold))
                        .accessibilityAddTraits(.isHeader)
                    let segments = groups.map(\.threadSegment)
                    ContinuumThread(segments)
                    // The Thread has its own accessibility label. Avoid repeating it to VoiceOver.
                    Text(ContinuumThread.summary(segments)).font(.subheadline).accessibilityHidden(true)
                    if fixture == .healthy {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(fixture.title).font(.headline).accessibilityAddTraits(.isHeader)
                            #if CONTINUUM_INTEGRATED
                            Text(world.certificate.renewsIn).font(.system(.largeTitle, design: .rounded).weight(.semibold))
                            #else
                            Text("4 days").font(.system(.largeTitle, design: .rounded).weight(.semibold))
                            #endif
                            Text("Shared signature remaining").font(.subheadline)
                            Button { detail = true } label: {
                                Label(fixture.action, systemImage: "chevron.right").font(.subheadline.weight(.medium))
                            }.buttonStyle(.plain)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(fixture.title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                            Text(fixture.explanation).font(.body)
                            Button(fixture.action) { detail = true }.buttonStyle(.borderedProminent).tint(Color.continuumAction)
                        }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                            .background(.thinMaterial, in: ContinuumShape.rounded(22))
                        Text("Signing status").font(.headline).accessibilityAddTraits(.isHeader)
                        ActivityGroupStatusRows(groups: groups)
                    }
                    Divider()
                    #if !CONTINUUM_INTEGRATED
                    Picker("Simulated state", selection: $fixture) {
                        ForEach(ActivityFixture.allCases) { f in Text(f.rawValue).tag(f) }
                    }
                    #endif
                    Text("Simulator concept. No actual state, account access or renewal.").font(.caption)
                }.padding(ContinuumLayout.screenInset)
            }
            #if CONTINUUM_INTEGRATED
            .onAppear { receiveFocus() }
            .onChange(of:world.focus) { _,_ in receiveFocus() }
            .onChange(of:world.tab) { _,_ in receiveFocus() }
            #endif
            .sheet(isPresented: $detail, onDismiss: {
                #if CONTINUUM_INTEGRATED
                focusedGroup = nil
                #endif
            }) {
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            #if CONTINUUM_INTEGRATED
                            Text(focusedGroup.flatMap { id in groups.first(where:{$0.id == id})?.title } ?? fixture.action).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                            if let id = focusedGroup, let group = groups.first(where:{$0.id == id}) {
                                ActivityGroupStatusRows(groups:[group])
                                Text(group.unconfirmedRenewal ? "Continuum would read back the earlier request; it will not repeat it." : group.readiness == .ready ? "This group’s signature is ready in the fixture." : fixture.recoveryExplanation)
                            } else { Text(fixture.recoveryExplanation) }
                            if fixture == .unknown, focusedGroup == nil || focusedGroup == ContinuumWorld.sharedGroup {
                                Button("Explore Mac recovery (preview)") { detail = false; focusedGroup = nil; world.show(.macRecovery) }.buttonStyle(.bordered)
                            }
                            #else
                            Text(fixture.action).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                            Text(fixture.recoveryExplanation)
                            #endif
                            if fixture == .healthy { ActivityGroupStatusRows(groups: groups) }
                            Text("Preview only. No request was sent.").font(.subheadline)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
                    }.navigationTitle(fixture == .healthy ? "Details" : "Recovery").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { detail = false } } }
                }
            }
        }
    }
}
