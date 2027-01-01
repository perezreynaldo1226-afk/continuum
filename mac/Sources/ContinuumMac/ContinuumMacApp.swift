import AppKit
import SwiftUI
import ContinuumMacCore

@main
struct ContinuumMacApp: App {
    var body: some Scene {
        WindowGroup("Continuum") {
            TabView {
                ReadinessView()
                    .tabItem { Label("Overview", systemImage: "square.grid.2x2") }
                InstallReviewView()
                    .tabItem { Label("Install & refresh", systemImage: "arrow.down.app") }
                TrialReviewView()
                    .tabItem { Label("Device trial", systemImage: "checkmark.shield") }
            }
            .frame(minWidth: 680, minHeight: 720)
            .tint(.teal)
        }
    }
}

struct ReadinessView: View {
    @State private var status: ToolchainStatus = .notChecked
    @State private var checking = false

    var body: some View {
        ScrollView {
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
            USBMuxPresenceBox()
            PackageBox()
            AccountBox()
            GroupBox("Installation and refresh") {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Ad-hoc signing and key-match fixtures passed", systemImage: "checkmark.circle")
                    Label("USB and wireless: transfer rehearsal only", systemImage: "lock")
                    Label("In-place refresh: rehearsal only", systemImage: "lock")
                    Text("Open Install & refresh to review a package and route. Apple certificate signing, real installation and refresh remain locked.")
                        .font(.callout).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
        }
        .padding(28)
        .frame(maxWidth: 940, alignment: .leading)
        }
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

// Reads a package the user chooses, and only reads it: what it says about itself, and its SHA-256.
struct PackageBox: View {
    @State private var result: Result<PackageEvidence, PackageProblem>?
    @State private var reading = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Package").font(.headline)
                    Spacer()
                    if reading { ProgressView().controlSize(.small) }
                    Button("Choose package…") { choose() }.disabled(reading)
                }
                switch result {
                case nil:
                    Text("No package chosen. Choosing one only reads it.").foregroundStyle(.secondary)
                case let .failure(problem):
                    Text(PackageBox.words(problem)).foregroundStyle(.red)
                case let .success(e):
                    Grid(alignment: .leading, verticalSpacing: 4) {
                        row("App", "\(e.displayName ?? e.appName)  ·  \(e.app.identifier)")
                        row("Version", "\(e.app.version ?? "?") (\(e.app.build ?? "?"))  ·  iOS \(e.app.minimumOS ?? "?") or later")
                        row("Parts", "the app" + e.extensions.map { ", " + $0.path }.joined() + "  ·  \(e.frameworks) frameworks")
                        row("Signatures", PackageBox.claimed(e) + "  (claimed, not verified)")
                        row("SHA-256", e.sha256)
                        row("Size", ByteCountFormatter.string(fromByteCount: Int64(e.size), countStyle: .file))
                    }.textSelection(.enabled)
                    ForEach(e.notes, id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary) }
                    Text("Every file's checksum matched. Nothing was extracted, and signatures and permissions aren't checked yet.").font(.callout).foregroundStyle(.secondary)
                }
            }.padding(8)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).font(label == "SHA-256" ? .system(.callout, design: .monospaced) : .body)
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "ipa")!]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        reading = true
        Task {
            result = await Task.detached {
                Result { try PackageInspection.inspect(url) }.mapError { ($0 as? PackageProblem) ?? .unreadable }
            }.value
            reading = false
        }
    }

    static func claimed(_ e: PackageEvidence) -> String {
        ([""] + e.extensions.map(\.path)).map { path -> String in
            let name = path.isEmpty ? "app" : String(path.split(separator: "/").last ?? "")
            switch e.claims[path] {
            case let .success(c)?: return "\(name): " + ["adhoc": "ad hoc", "cms": "signed", "codeDirectoryOnly": "no signature"][c.kind.rawValue]!
            case .failure(.unsigned)?: return "\(name): unsigned"
            default: return "\(name): unreadable"
            }
        }.joined(separator: ", ")
    }

    static func words(_ p: PackageProblem) -> String {
        switch p {
        case .unreadable: return "The file couldn't be read."
        case .tooLarge: return "The file is larger than 2 GB."
        case let .archive(z): return "The package isn't a safe archive: \(z)."
        case .noApp: return "There's no app in the package."
        case .severalApps: return "The package holds more than one app."
        case let .info(part): return "The description of \(part) is missing or incomplete."
        case let .executableMissing(part): return "The program of \(part) is missing."
        case let .identifier(part): return "\(part) isn't named as a part of this app."
        case .changedWhileRead: return "The file changed while it was read. Choose it again."
        }
    }
}

// Made-up data until a real, read-only account backend is qualified. Labelled on screen.
struct AccountBox: View {
    private let snapshot = try? SimulatedAccount.example.snapshot()

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Signing account").font(.headline)
                    Text("SIMULATED").font(.caption.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.orange.opacity(0.25), in: Capsule())
                    Spacer()
                }
                if let s = snapshot {
                    Text("App IDs left: \(s.appIDsLeft.map(String.init) ?? "unknown")  ·  iPhone registered: \(s.deviceRegistered.map { $0 ? "yes" : "no" } ?? "unknown")")
                    ForEach(s.certificates, id: \.fingerprint) { c in
                        Text("\(c.commonName ?? "Certificate")  ·  key \(AccountBox.words(c.key))  ·  until \(c.notAfter.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? "unknown")")
                            .foregroundStyle(.secondary)
                    }
                    Text(AccountBox.words(AccountPlanning.readiness(kind: .update, appIDs: 0, snapshot: s, now: Date())))
                        .font(.callout)
                }
                Text("No Apple account is contacted. A real account will only ever be read here; nothing is revoked or created by itself.")
                    .font(.callout).foregroundStyle(.secondary)
            }.padding(8)
        }
    }

    static func words(_ k: KeyMatch) -> String {
        switch k { case .matches: "on this Mac"; case .different: "doesn't match"; case .noKeyHere: "not on this Mac"; case .unknown: "unknown" }
    }

    static func words(_ r: Readiness) -> String {
        switch r {
        case .ready: "Ready to sign an update."
        case let .needs(n): "Still needed: " + n.joined(separator: " ")
        case let .unknown(why): why
        }
    }
}
