import AppKit
import Combine
import ContinuumCore
import MacSigningAdapter
import SwiftUI

/// Source and interface are present in standard builds; physical secret export
/// is enabled only in a separately qualified development build.
@MainActor
struct IdentityHandoffView: View {
    @ObservedObject var workspace: MacWorkspace
    @ObservedObject var controller: MacHandoffController
    let signingReview: MacSigningReview?
    @Binding var busy: Bool
    @State private var typed = ""

    private var liveEnabled: Bool {
        #if CONTINUUM_ENABLE_SENTINEL_HANDOFF_TRIAL
        true
        #else
        false
        #endif
    }

    private var current: MacHandoffSelection? {
        guard let signingReview, let device = workspace.chosen,
              workspace.transport == .usb, workspace.package?.digest == signingReview.source else { return nil }
        return MacHandoffSelection(review: signingReview, device: device.id)
    }

    var body: some View {
        GroupBox("One-time certificate transfer") {
            VStack(alignment: .leading, spacing: 10) {
                Label("Share the existing development identity", systemImage: "key")
                    .font(.headline)
                Text("The Mac keeps its signing identity. A copy of its private key will be stored on the selected iPhone. No certificate is created or revoked.")
                    .foregroundStyle(.secondary)
                if !liveEnabled {
                    Label("Physical transfer locked pending receiver qualification", systemImage: "lock")
                        .foregroundStyle(.secondary)
                    Text("This development build cannot export a signing identity. The approved transfer test build must enable the Sentinel handoff trial explicitly.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let signingReview, let current {
                    Text("Device: " + (workspace.chosen?.name ?? "Selected USB device"))
                    Text("App: " + current.identifier)
                    Text("Certificate: " + signingReview.identity.label)
                    Text(current.certificate).font(.system(.caption, design: .monospaced))
                    Text("Profile expires: " + signingReview.profile.metadata.expiresAt.formatted())
                } else {
                    Text("Select USB in Install & refresh, choose the exact installed importer-capable Sentinel IPA and its existing development certificate/profile, then match signing inputs above.")
                        .font(.callout).foregroundStyle(.secondary)
                }

                if let selection = controller.selection, selection != current {
                    Label("The original reviewed selection is no longer active. Restore it before continuing.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }

                switch controller.phase {
                case .idle:
                    Text("On the phone, open Sentinel and create a fresh certificate import request.")
                    Button("Review phone request…") { begin() }
                        .disabled(!liveEnabled || busy || current == nil)
                case .reviewing:
                    progress("Checking the installed fixture, USB device and phone request…")
                case .ready:
                    reviewedRequest
                case .transferring:
                    progress("Exporting the selected identity and staging its encrypted copy. Do not disconnect.")
                case .awaitingReceipt:
                    deliveredSection
                case .checkingReceipt:
                    progress("Checking the phone’s proof of key possession…")
                case .verified:
                    Label("Phone proved possession of the same private key", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.teal)
                    Text("Sentinel also reports device-only storage and removal of its staging file. These are app reports, not independent hardware attestation.")
                        .font(.caption).foregroundStyle(.secondary)
                case .stopped:
                    Label("Transfer stopped or uncertain. Do not retry.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text("Inspect the phone and reconcile this attempt before starting another. No automatic recovery or certificate replacement is performed.")
                        .font(.callout)
                }
                if controller.localStagingRemoved == false {
                    Label("Mac staging cleanup remains unconfirmed; inspect before another attempt.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if let message = controller.message {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
        .onChange(of: current) { _ in
            typed = ""
            controller.hideCode()
            if controller.phase == .ready && controller.selection != current { controller.discardReview() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            controller.hideCode()
        }
        .onDisappear {
            typed = ""
            controller.hideCode()
        }
    }

    private var reviewedRequest: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let request = controller.request {
                Label("Fresh phone request matches the selected identity and profile", systemImage: "checkmark.circle")
                    .foregroundStyle(.teal)
                Text("Request: " + request.request.requestID.uuidString.lowercased())
                    .font(.system(.caption, design: .monospaced))
                Text("Profile SHA-256: " + request.request.profileSHA256)
                    .font(.system(.caption, design: .monospaced))
                Text("Expires: " + request.request.expiresAt.formatted())
            }
            Text("Only proceed if you initiated this request on your iPhone and intend to copy the private key to it. Type TRANSFER to confirm.")
                .font(.callout)
            TextField("TRANSFER", text: $typed).disabled(busy)
            TimelineView(.periodic(from: Date(), by: 1)) { context in
                HStack {
                    Button("Transfer certificate once") { send() }
                        .disabled(!liveEnabled || busy || !controller.canConfirm(typed, current: current, now: context.date))
                    Button("Cancel review") { controller.discardReview(); typed = "" }.disabled(busy)
                }
            }
        }
    }

    private var deliveredSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(controller.copyReportedSuccess == true ? "Encrypted copy reported; import not verified" : "Copy outcome uncertain; do not resend",
                  systemImage: controller.copyReportedSuccess == true ? "checkmark.circle" : "exclamationmark.triangle")
            Text("If Sentinel shows the matching request and received file, enter the separate code there. Never share this code or put it in logs.")
            TimelineView(.periodic(from: Date(), by: 1)) { context in
                if let request = controller.request, request.request.expiresAt > context.date {
                    if let code = controller.displayedCode(current: current, now: context.date) {
                        Text(code)
                            .font(.system(.title3, design: .monospaced))
                            .privacySensitive()
                            .textSelection(.disabled)
                        Button("Hide code") { controller.hideCode() }
                    } else {
                        Button("Reveal one-time code") { controller.revealCode(current: current) }
                            .disabled(busy || current != controller.selection || controller.localStagingRemoved != true)
                    }
                } else {
                    Text("Import request expired. Do not resend. You can still check for an existing receipt.")
                        .foregroundStyle(.secondary)
                        .onAppear { controller.forgetExpiredCode() }
                }
            }
            Button("Verify phone receipt") { verify() }
                .disabled(!liveEnabled || busy || current != controller.selection || current == nil)
        }
    }

    private func progress(_ title: String) -> some View {
        HStack { ProgressView().controlSize(.small); Text(title) }
    }

    private func begin() {
        guard liveEnabled, !busy, let signingReview, let current else { return }
        typed = ""
        busy = true
        Task { defer { busy = false }; await controller.begin(review: signingReview, device: current.device) }
    }

    private func send() {
        guard liveEnabled, !busy, controller.canConfirm(typed, current: current) else { return }
        let confirmation = typed
        let target = current
        typed = ""
        busy = true
        Task { defer { busy = false }; await controller.confirm(confirmation, current: target) }
    }

    private func verify() {
        guard liveEnabled, !busy, let current, current == controller.selection else { return }
        busy = true
        Task { defer { busy = false }; await controller.verify(current: current) }
    }
}
