// Continuum Advanced lab: technical details, a privacy-preserving diagnostic report, and the safety checks (Phase 5, #65).
// Claude's part of Settings. Simulator-only design study with fictional data: it reads no device, account, certificate,
// log or file, writes nothing, sends nothing and has no network code. Every action is simulated and says so.
//
// Launch arguments: -screen advanced|details|report|safety  [-names] [-sources] [-preview: scroll to the report text]

import SwiftUI

private let actionTint = Color(red: 0.05, green: 0.55, blue: 0.55)
private func flag(_ f: String) -> Bool { ProcessInfo.processInfo.arguments.contains(f) }
private func value(_ k: String) -> String? {
    let a = ProcessInfo.processInfo.arguments
    guard let i = a.firstIndex(of: k), i + 1 < a.count else { return nil }
    return a[i + 1]
}

enum AdvancedPage: String, Hashable { case details, report, safety }

// MARK: - Advanced: three doors, nothing that weakens a check

/// Standalone: its own navigation stack. Embedded (Settings › Advanced): use AdvancedList inside the host's stack.
struct Advanced: View {
    @State private var path: [AdvancedPage]
    init(start: AdvancedPage?) { _path = State(initialValue: start.map { [$0] } ?? []) }
    var body: some View { NavigationStack(path: $path) { AdvancedList() } }
}

struct AdvancedList: View {
    @State private var detailedLog = false
    var body: some View {
            List {
                Section {
                    NavigationLink(value: AdvancedPage.details) {
                        AdvancedRow("Technical Details", "Versions, signing and pairing, in technical terms", "cpu")
                    }
                } footer: { Text("The same facts Activity explains in everyday words.") }
                Section {
                    NavigationLink(value: AdvancedPage.report) {
                        AdvancedRow("Diagnostic Report", "See exactly what's in it before you share it", "doc.text.magnifyingglass")
                    }
                    Toggle(isOn: $detailedLog) {
                        AdvancedRow("Keep a Detailed Log", "Stays on this iPhone · cleared after 7 days", "list.bullet.rectangle")
                    }
                } header: { Text("Diagnostics") } footer: {
                    Text("Continuum never sends a report or log by itself. Simulated here: nothing is recorded.")
                }
                Section {
                    NavigationLink(value: AdvancedPage.safety) {
                        AdvancedRow("Safety Checks", "All 8 always on", "checkmark.shield")
                    }
                } footer: { Text("Advanced settings explain the checks. None of them can be turned off.") }
            }
            .navigationTitle("Advanced")
            .navigationDestination(for: AdvancedPage.self) { page in
                switch page {
                case .details: Details()
                case .report: Report()
                case .safety: Safety()
                }
            }
    }
}

private struct AdvancedRow: View {
    let title: String, detail: String, symbol: String
    init(_ t: String, _ d: String, _ s: String) { title = t; detail = d; symbol = s }
    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        } icon: { Image(systemName: symbol).foregroundStyle(actionTint) }
    }
}

// MARK: - Technical details: facts, never identifiers

private struct Details: View {
    var body: some View {
        List {
            Section("Signing") {
                LabeledContent("Certificate", value: "Development · free account")
                LabeledContent("Valid until", value: "4 Jan, 10:12")
                LabeledContent("App IDs this week", value: "3 of 10")
                LabeledContent("Apps signed", value: "12 of 12")
            }
            Section {
                LabeledContent("Pairing file", value: "Present")
                LabeledContent("Last checked", value: "Today, 09:30")
                LabeledContent("Renewal helper", value: "Reachable")
            } header: { Text("Pairing") } footer: {
                Text("Identifiers such as the device ID, team ID and certificate serial are never shown here or in a report.")
            }
            Section {
                LabeledContent("Continuum", value: "Design lab")
                LabeledContent("iOS", value: "18.2")
            } header: { Text("Versions") } footer: {
                Text("Exact LiveContainer, SideStore and BariStore versions and their licences are in About Continuum.")
            }
        }
        .navigationTitle("Technical Details").navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Diagnostic report: what's in it, what never is, and the text itself

private struct Report: View {
    @State private var names = flag("-names")
    @State private var sources = flag("-sources")
    @State private var sharing = false
    var text: String {
        let app = names ? "Atlas" : "app 3 of 12"
        let src = sources ? "fieldnotes.example" : "source 2 of 4"
        return """
        Continuum diagnostic report
        Made 30 Dec 09:41 on this iPhone

        Continuum  design lab
        iOS        18.2 · iPhone
        Signing    free account · valid 4 days
        App IDs    3 of 10 this week
        Pairing    present · checked 09:30

        Recent events
        09:30  renewal check: ready
        09:31  \(app): signature ready
        09:33  \(src): refused (plain HTTP)
        """
    }
    var body: some View {
        ScrollViewReader { proxy in
        List {
            Section("Always included") {
                Fact("Versions of Continuum and iOS, and the iPhone model")
                Fact("Each step's result and time: renewal, signing, pairing, sources")
                Fact("Counts, such as App IDs used and apps signed")
            }
            Section {
                Never("Apple Account email and password")
                Never("Device ID, team ID and certificate serials")
                Never("Signing keys and the pairing file")
                Never("Your apps' data")
            } header: { Text("Never included") } footer: {
                Text("There's no switch for these: they stay out of every report.")
            }
            Section {
                Toggle("Include app names", isOn: $names)
                Toggle("Include source addresses", isOn: $sources)
            } header: { Text("Your choice") } footer: {
                Text("Off by default. Without them, apps and sources are numbered, so problems can still be told apart.")
            }
            Section("The report") {
                Text(text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
            }.id("report")
            Section {
                Button { sharing = true } label: { Label("Share Report…", systemImage: "square.and.arrow.up") }
            } footer: { Text("You choose where it goes. It's made on this iPhone and leaves only when you share it.") }
        }
        .onAppear { if flag("-preview") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { proxy.scrollTo("report", anchor: .top) } } }
        }
        .navigationTitle("Diagnostic Report").navigationBarTitleDisplayMode(.inline)
        .alert("Simulated", isPresented: $sharing) { Button("OK") {} } message: {
            Text("In the app, the share sheet would open with exactly the text above. Nothing was sent.")
        }
    }
}

private struct Fact: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View { Label(text, systemImage: "checkmark").labelStyle(Line(tint: actionTint)) }
}
private struct Never: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View { Label(text, systemImage: "minus.circle").labelStyle(Line(tint: .secondary)) }
}
private struct Line: LabelStyle {
    let tint: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            configuration.icon.foregroundStyle(tint).accessibilityHidden(true)
            configuration.title
        }
    }
}

// MARK: - Safety checks: explained, never switchable

private struct Safety: View {
    let checks: [(String, String)] = [
        ("Secure sources only", "Plain HTTP, failed certificates and insecure redirects are refused."),
        ("Source changes need review", "Updates pause when a source's address or declared identity changes."),
        ("Continuum's own certificate is protected", "It is never offered for revocation."),
        ("One certificate at a time", "Revoking needs your typed confirmation, every time."),
        ("No automatic certificates", "A new certificate is only made when you ask."),
        ("Apps are never removed for you", "Nothing is deleted, re-signed or replaced without your say."),
        ("Pairing file kept", "It is never reset or replaced."),
        ("No silent retries", "After a failure, Continuum waits until a retry is known to be safe."),
    ]
    var body: some View {
        List {
            Section {
                ForEach(checks, id: \.0) { c in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Image(systemName: "checkmark.shield.fill").foregroundStyle(actionTint).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(c.0).font(.body.weight(.medium))
                            Text(c.1).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: { Text("All always on") } footer: {
                Text("These protect your account, your apps and your iPhone. They can't be turned off, here or anywhere else.")
            }
        }
        .navigationTitle("Safety Checks").navigationBarTitleDisplayMode(.inline)
    }
}
