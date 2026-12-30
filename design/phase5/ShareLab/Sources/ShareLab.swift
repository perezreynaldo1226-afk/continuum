// Continuum Share lab: sharing an app or source, receiving a shared link, and Mac-assisted recovery (Phase 5, #65).
// Claude's part of Ecosystem. Simulator-only design study with fictional data: it sends, receives, fetches, pairs,
// connects to a Mac and installs nothing. Every action is simulated and says so.
//
// Launch arguments: -screen share|receive|receive-known|mac

import SwiftUI

private let actionTint = Color(red: 0.05, green: 0.55, blue: 0.55)    // The one action colour.

struct Item {
    let app: String
    let line: String
    let symbol: String
    let hue: Double
    let version: String
    let source: String
    let host: String
    static let atlas = Item(app: "Atlas", line: "Keep your favourite places close", symbol: "globe.americas", hue: 0.58,
                            version: "2.1", source: "Field Notes", host: "fieldnotes.example")
}

struct Mark: View {
    let item: Item
    var side: CGFloat = 60
    var body: some View {
        RoundedRectangle(cornerRadius: side * 0.225, style: .continuous)
            .fill(LinearGradient(colors: [Color(hue: item.hue, saturation: 0.55, brightness: 0.92), Color(hue: item.hue, saturation: 0.75, brightness: 0.68)],
                                 startPoint: .top, endPoint: .bottom))
            .overlay(Image(systemName: item.symbol).font(.system(size: side * 0.44, weight: .medium)).foregroundStyle(.white))
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

@main
struct ShareLabApp: App {
    let screen: String = {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "-screen"), i + 1 < a.count else { return "share" }
        return a[i + 1]
    }()
    var body: some Scene {
        WindowGroup {
            Group {
                switch screen {
                case "receive": Receive(known: false)
                case "receive-known": Receive(known: true)
                case "mac": MacRecovery()
                default: Share()
                }
            }
            .tint(actionTint)
        }
    }
}

// MARK: - Share: say exactly what is sent, and what isn't

struct Share: View {
    let item = Item.atlas
    @State private var said = ""
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    HStack(spacing: 14) {
                        Mark(item: item)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.app).font(.title2.weight(.bold))
                            Text("From \(item.source)").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("You're sending a link").font(.headline)
                        Text("It tells the other person where \(item.app) is published, so their own Continuum can find it, check it and install it with their own account. The source address is included as text, so it works even where the link can't open Continuum directly.")
                            .foregroundStyle(.secondary)
                    }
                    // What the message looks like, so nothing about it is a surprise.
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(item.app) on Continuum").font(.subheadline.weight(.semibold))
                        Text("\(item.line) · from \(item.source)").font(.footnote).foregroundStyle(.secondary)
                        Text("Source: https://\(item.host)/apps.json").font(.caption.monospaced()).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)     // Never cut: it's the part to copy.
                        Text("In Continuum: Discover › Sources › Add, then paste this address.").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(.secondarySystemBackground)))
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Message preview: \(item.app) on Continuum, from \(item.source)")
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Not included").font(.headline)
                        Group {
                            Label("The app itself", systemImage: "shippingbox")
                            Label("Your data in \(item.app)", systemImage: "doc")
                            Label("Your Apple account or anything about this iPhone", systemImage: "person.crop.circle")
                        }
                        .font(.subheadline)
                    }
                }
                .padding(20)
            }
            .navigationTitle("Share")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Button { said = "Share sheet would open (simulated: nothing was sent)." } label: {
                        Label("Share Link…", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    Text(said.isEmpty ? "Simulated. Nothing is sent from this study." : said).font(.footnote).foregroundStyle(.secondary)
                }
                .padding(16).background(.bar)
            }
        }
    }
}

// MARK: - Receive: a shared link goes through the same checks as adding a source yourself

struct Receive: View {
    let known: Bool             // Whether the link's source is already one of yours.
    let item = Item.atlas
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Label("Shared with you by a link. Continuum can't confirm who sent it.", systemImage: "link")
                        .font(.subheadline).foregroundStyle(.secondary)
                    HStack(spacing: 14) {
                        Mark(item: item, side: 72)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.app).font(.system(.title, design: .rounded).weight(.bold))
                            Text(item.line).font(.subheadline)
                            Text("Version \(item.version)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Where it comes from").font(.headline)
                        LabeledContent("Source", value: item.source)
                        LabeledContent("Address", value: item.host)
                        LabeledContent("Connection", value: "Secure (HTTPS)")
                        LabeledContent("In your sources", value: known ? "Yes" : "Not yet")
                    }
                    .font(.subheadline)
                    Text(known
                         ? "\(item.source) is already one of your sources. Opening \(item.app) shows its usual page, where you can review it before installing."
                         : "To see \(item.app), Continuum first adds \(item.source) to your sources, after showing you its preview. Adding a source installs nothing.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .navigationTitle("Shared App")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Not Now") {} } }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Button {} label: {
                        Text(known ? "View \(item.app)" : "Preview \(item.source)…").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    Text("Simulated. Nothing was fetched.").font(.footnote).foregroundStyle(.secondary)
                }
                .padding(16).background(.bar)
            }
        }
    }
}

// MARK: - Mac-assisted recovery: what Activity offers when this iPhone can't repair something on its own

struct MacRecovery: View {
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: "laptopcomputer.and.iphone").font(.system(size: 44, weight: .light)).foregroundStyle(actionTint)
                            .accessibilityHidden(true)
                        Text("A Mac can help with this").font(.system(.title, design: .rounded).weight(.bold))
                        Text("This iPhone can't re-create its connection to Continuum on its own. A Mac you own can try, while both are together.")
                            .foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        Text("What happens").font(.headline)
                        Step(n: 1, text: "Open Continuum for Mac and connect this iPhone with a cable.")
                        Step(n: 2, text: "Approve on both: the Mac asks, and this iPhone asks \"Trust this computer?\".")
                        Step(n: 3, text: "The Mac tries to re-create the connection, then this iPhone checks that it works.")
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Good to know").font(.headline)
                        Group {
                            Label("Not needed for everyday use. If the connection is lost again, Activity will tell you.", systemImage: "calendar")
                            Label("Nothing happens on the Mac without your approval there.", systemImage: "hand.raised")
                            Label("Proposed recovery: what it can repair, and what it leaves untouched, will be tested before it's offered.", systemImage: "checklist")
                        }
                        .font(.subheadline)
                    }
                    Text("Continuum for Mac is a future, optional companion. This is a design study: nothing connects to a Mac.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .navigationTitle("Recovery")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Back") {} } }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Button {} label: { Text("Show How to Get Continuum for Mac").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                    Button("I Don't Have a Mac") {}.font(.subheadline)
                }
                .padding(16).background(.bar)
            }
        }
    }
}

struct Step: View {
    let n: Int
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(n)").font(.subheadline.weight(.bold)).foregroundStyle(.white)
                .frame(width: 26, height: 26).background(Circle().fill(actionTint))
                .accessibilityHidden(true)
            Text(text).font(.subheadline)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(n): \(text)")
    }
}
