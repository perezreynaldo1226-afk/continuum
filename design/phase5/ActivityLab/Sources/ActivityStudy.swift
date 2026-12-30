import SwiftUI
// Isolated Phase 5 concept. No networking, installation, signing, account or device access.
enum Readiness: String, CaseIterable {
    case ready, expired, unknown
    var wording: String {
        switch self { case .ready: return "Signature ready"; case .expired: return "Renewal needed"; case .unknown: return "Status unknown" }
    }
    var symbol: String {
        switch self { case .ready: return "checkmark.circle"; case .expired: return "clock.badge.exclamationmark"; case .unknown: return "questionmark.circle" }
    }
}
struct SigningGroup: Identifiable {
    let id: String
    let title: String
    let count: Int
    let state: Readiness
}
enum Fixture: String, CaseIterable, Identifiable {
    case healthy = "Healthy", sharedExpired = "Shared expired", ownExpired = "One app expired", unknown = "Status unknown", uncertain = "Outcome unclear"
    var id: String { rawValue }
    var groups: [SigningGroup] {
        let shared: Readiness = self == .sharedExpired ? .expired : (self == .unknown || self == .uncertain ? .unknown : .ready)
        return [.init(id: "shared", title: "Shared signature", count: 11, state: shared),
                .init(id: "own", title: "Terminal", count: 1, state: self == .ownExpired ? .expired : .ready)]
    }
    var title: String {
        switch self {
        case .healthy: return "Everything is on track"
        case .sharedExpired: return "11 apps need renewal"
        case .ownExpired: return "Terminal needs renewal"
        case .unknown: return "11 app statuses unavailable"
        case .uncertain: return "Renewal outcome unknown"
        }
    }
    var summary: String {
        switch self {
        case .healthy: return "12 app signatures are ready."
        case .sharedExpired, .unknown, .uncertain: return "Terminal’s signature is ready independently."
        case .ownExpired: return "Your other 11 app signatures are ready."
        }
    }
    var reason: String {
        switch self {
        case .healthy: return "No recovery needed. The shared signature has 4 days remaining in this fixture."
        case .sharedExpired, .ownExpired: return "The selected signing group has a confirmed expiry. Check the available renewal route before making a change."
        case .unknown: return "The status check could not finish. Expiry is not known. Check connectivity without signing in."
        case .uncertain: return "An earlier request has no confirmed outcome. Do not resend it. Read back its recorded state first."
        }
    }
    var next: String {
        switch self {
        case .healthy: return "View status details"
        case .sharedExpired, .ownExpired: return "Check renewal options"
        case .unknown: return "Check connection"
        case .uncertain: return "Check recorded outcome"
        }
    }
}
struct ThreadMark: View {
    let state: Readiness
    var body: some View {
        HStack(spacing: state == .ready ? 0 : 7) {
            Capsule().fill(Color.teal).frame(height: 2)
            Image(systemName: state.symbol).font(.caption.weight(.semibold))
                .foregroundStyle(state == .ready ? Color.teal : Color.secondary)
                .padding(.horizontal, 5)
            if state == .unknown {
                Path { p in p.move(to: .init(x: 0, y: 1)); p.addLine(to: .init(x: 110, y: 1)) }
                    .stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, dash: [4,4])).frame(width: 110, height: 2)
            } else {
                Capsule().fill(state == .ready ? Color.teal : Color.orange).frame(height: 2)
            }
        }.accessibilityHidden(true)
    }
}
struct ActivityStudy: View {
    @State private var fixture: Fixture = .healthy
    @State private var detail = false
    var overall: Readiness {
        if fixture.groups.contains(where: { $0.state == .unknown }) { return .unknown }
        if fixture.groups.contains(where: { $0.state == .expired }) { return .expired }
        return .ready
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Text("Activity").font(.system(size: 38, weight: .bold, design: .rounded))
                        .accessibilityAddTraits(.isHeader)
                    ThreadMark(state: overall)
                    VStack(alignment: .leading, spacing: 10) {
                        Text(fixture.title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                        if fixture == .healthy {
                            Text("4 days").font(.system(.largeTitle, design: .rounded).weight(.semibold))
                            Text("Shared signature remaining").font(.subheadline).foregroundStyle(.secondary)
                        }
                        Text(fixture.summary).font(.subheadline).foregroundStyle(.secondary)
                        if fixture != .healthy { Text(fixture.reason).font(.subheadline) }
                        Button(fixture.next) { detail = true }.buttonStyle(.borderedProminent).tint(Color.teal)
                    }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 22))
                    Text("Signing status").font(.headline).accessibilityAddTraits(.isHeader)
                    ForEach(fixture.groups) { group in
                        HStack(alignment: .center, spacing: 12) {
                            Image(systemName: group.state.symbol).font(.title3).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(group.title).font(.body.weight(.medium))
                                Text("\(group.count) \(group.count == 1 ? "app" : "apps") · \(group.state.wording)")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if group.state == .ready && group.id == "shared" {
                                Text("4d").font(.subheadline).monospacedDigit()
                            }
                        }.accessibilityElement(children: .combine)
                        Divider()
                    }
                    Text("Renewal methods").font(.headline).accessibilityAddTraits(.isHeader)
                    Label("On-device · Not checked", systemImage: "iphone").font(.subheadline)
                    Label("Mac companion · Future concept", systemImage: "laptopcomputer").font(.subheadline).foregroundStyle(.secondary)
                    Divider()
                    Picker("Simulated state", selection: $fixture) {
                        ForEach(Fixture.allCases) { f in Text(f.rawValue).tag(f) }
                    }
                    Text("Simulator concept. No real status, account access, or renewal.").font(.caption).foregroundStyle(.secondary)
                }.padding(20)
            }
            .sheet(isPresented: $detail) {
                NavigationStack {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(fixture.next).font(.title2.bold())
                        Text(fixture.reason)
                        Text("Preview only. No request was sent.").font(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                    }.padding(24).navigationTitle("Recovery").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { detail = false } } }
                }
            }
        }
    }
}
@main struct ActivityLabApp: App {
    var body: some Scene { WindowGroup { ActivityStudy() } }
}
