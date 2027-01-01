import SwiftUI
import ContinuumMacCore

struct USBMuxPresenceBox: View {
    @State private var probe = USBMuxProbe()
    @State private var outcome: USBMuxOutcome?
    @State private var busy = false

    var body: some View {
        GroupBox("USB and network presence") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Local Mac device multiplexer").font(.headline)
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button("Check routes") {
                        busy = true
                        let selectedProbe = probe
                        Task {
                            outcome = await Task.detached { selectedProbe.list() }.value
                            busy = false
                        }
                    }.disabled(busy)
                }
                switch outcome {
                case nil: Text("Not checked").foregroundStyle(.secondary)
                case .unavailable: Text("Local device multiplexer unavailable.").foregroundStyle(.secondary)
                case .timedOut: Text("Local route check timed out.").foregroundStyle(.secondary)
                case .malformed: Text("Unqualified response; no route can be shown.").foregroundStyle(.secondary)
                case let .observed(rows):
                    if rows.isEmpty { Text("No USB or network device listed.").foregroundStyle(.secondary) }
                    ForEach(rows, id: \.reference) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Device reference \(row.reference.prefix(8))").font(.subheadline)
                            HStack(spacing: 16) {
                                Label(words(row.usbCount, "USB"), systemImage: "cable.connector")
                                Label(words(row.wirelessCount, "Network"), systemImage: "wifi")
                            }.font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                Text("Presence only. Network does not prove Wi-Fi, pairing, an authenticated session or install readiness. References are local to this window; no device identifier is displayed.")
                    .font(.callout).foregroundStyle(.secondary)
            }.padding(8)
        }
    }

    private func words(_ count: Int, _ route: String) -> String {
        switch count {
        case 0: "\(route): not listed"
        case 1: "\(route): listed"
        default: "\(route): ambiguous"
        }
    }
}
