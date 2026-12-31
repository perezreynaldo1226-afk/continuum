import AppKit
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
            DevicesBox()
            Text("Looking for devices only reads what Xcode's device service knows. Pairing, signing and installation are not implemented.")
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

// Asks Apple's device list only when pressed. Until its format is qualified from one authorized run, no device is shown:
// only whether an answer came, and a report of its format (field names and kinds, no values) to copy.
struct DevicesBox: View {
    @State private var outcome: DeviceListOutcome?
    @State private var looking = false
    @State private var report: String?

    var body: some View {
        GroupBox {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Devices").font(.headline)
                    Text(message).foregroundStyle(.secondary).accessibilityIdentifier("devicesStatus")
                    if case let .formatNotQualified(shape) = outcome {
                        Button("Review format report…") { report = shape.lines.joined(separator: "\n") }
                    }
                }
                Spacer()
                if looking { ProgressView().controlSize(.small) }
                Button("Look for devices") {
                    looking = true
                    Task {
                        outcome = await Task.detached { DeviceInventory().list() }.value
                        looking = false
                    }
                }.disabled(looking)
            }.padding(8)
        }
        .sheet(isPresented: Binding(get: { report != nil }, set: { if !$0 { report = nil } })) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Format report").font(.headline)
                Text("Field names and kinds only, no values. Read it before sharing: a name that is really a device's or a person's may still appear.")
                    .font(.callout).foregroundStyle(.secondary)
                ScrollView { Text(report ?? "").font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading) }
                HStack {
                    Spacer()
                    Button("Close") { report = nil }.keyboardShortcut(.cancelAction)
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report ?? "", forType: .string)
                        report = nil
                    }.keyboardShortcut(.defaultAction)
                }
            }.padding(20).frame(minWidth: 480, minHeight: 360)
        }
    }

    private var message: String {
        if looking { return "Asking Xcode's device service…" }
        switch outcome {
        case nil: return "Not looked yet"
        case .toolUnavailable: return "Xcode's device tool couldn't run"
        case .timedOut: return "The device service didn't answer in time"
        case let .failed(status): return "The device service answered with an error (\(status))"
        case .noResult: return "The device service gave no list"
        case .unreadable: return "The device list couldn't be read"
        case .formatNotQualified: return "A device list came back. Its format isn't checked yet, so no device is shown."
        }
    }
}
