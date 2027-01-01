import SwiftUI
import ContinuumMacCore

@main
struct ContinuumMacApp: App {
    var body: some Scene {
        WindowGroup("Continuum") {
            ReadinessView()
                .frame(minWidth: 560, minHeight: 360)
        }
    }
}

struct ReadinessView: View {
    @State private var status: ToolchainStatus = .notChecked
    @State private var checking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 12) {
                Image(systemName: "infinity").font(.system(size: 32, weight: .medium))
                    .accessibilityHidden(true)
                Text("Continuum").font(.system(.largeTitle, design: .rounded, weight: .semibold))
            }
            Text("Mac companion").font(.title2)
            GroupBox {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Device tools").font(.headline)
                        Text(message).foregroundStyle(.secondary)
                            .accessibilityIdentifier("toolchainStatus")
                    }
                    Spacer()
                    if checking { ProgressView().controlSize(.small) }
                    Button("Check tools") {
                        checking = true
                        Task {
                            status = await Task.detached { ToolchainProbe.check() }.value
                            checking = false
                        }
                    }.disabled(checking)
                }.padding(8)
            }
            Text("This check only locates Xcode's device tool. Device connections, signing and installation are not implemented.")
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(28)
        .tint(Color.teal)
    }

    private var message: String {
        if checking { return "Checking local tools…" }
        switch status {
        case .notChecked: return "Not checked"
        case .available: return "Device tool found"
        case .unavailable: return "Device tool not found or Xcode is not configured"
        case .timedOut: return "The tool check timed out"
        case .unableToRun: return "The tool check could not run"
        }
    }
}
