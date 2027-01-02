// Continuum Next — AccountUI: Reusable SwiftUI views for iOS 16+ and macOS 13+ hosts.

import AccountEngine
import ContinuumCore
import SwiftUI

private extension Color {
    static let accountAction = Color(red: 0.05, green: 0.55, blue: 0.55)
    static let accountWarning = Color.orange
}

public struct AccountRootView: View {
    @ObservedObject private var viewModel: AccountViewModel
    @State private var accountLabel = ""
    @State private var twoFactorCode = ""
    @State private var confirmedSignIn = false
    @State private var pendingAction: PendingConsent?

    private struct PendingConsent: Identifiable {
        let id = UUID()
        let action: AccountMutationAction
        let title: String
        let summary: String
        let perform: @MainActor (AccountMutationConsent) async -> Void
    }

    public init(viewModel: AccountViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        NavigationStack {
            List {
                if let decision = viewModel.pendingDecision {
                    Section("Action Needed") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(AccountViewModel.decisionSummary(for: decision))
                                .font(.subheadline)
                                .foregroundStyle(Color.accountWarning)
                            Button("Dismiss") {
                                viewModel.setPendingDecision(nil)
                            }
                            .font(.caption)
                        }
                        .padding(.vertical, 2)
                    }
                }

                if let diag = viewModel.diagnostic {
                    Section("Account Guidance") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(diag.title)
                                .font(.headline)
                                .foregroundStyle(diag.retrySafety == .neverAutoRetry ? Color.accountWarning : Color.primary)
                            Text(diag.explanation)
                                .font(.subheadline)
                            ForEach(diag.recommendedActions, id: \.self) { step in
                                Text("• \(step)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if let session = viewModel.session {
                    signedInSections(session: session)
                } else if viewModel.pendingTwoFactorChallengeID != nil {
                    twoFactorSection
                } else {
                    signedOutSection
                }

                if !viewModel.openRequests.isEmpty {
                    Section("Unsettled App ID Requests") {
                        ForEach(viewModel.openRequests, id: \.identifier) { req in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(req.identifier)
                                    .font(.subheadline.weight(.medium))
                                Text("Team \(req.team) · \(req.state.rawValue) · checks: \(req.checks)")
                                    .font(.caption)
                                    .foregroundStyle(Color.accountWarning)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Account")
            .toolbar {
                if viewModel.session != nil {
                    ToolbarItem(placement: .automatic) {
                        Button("Refresh") {
                            Task { await viewModel.refreshAccountState() }
                        }
                        .disabled(viewModel.isBusy)
                    }
                }
            }
            .alert(
                "Account Notice",
                isPresented: Binding(
                    get: { viewModel.noticeMessage != nil },
                    set: { if !$0 { viewModel.noticeMessage = nil } }
                )
            ) {
                Button("OK") { viewModel.noticeMessage = nil }
            } message: {
                Text(viewModel.noticeMessage ?? "")
            }
            .confirmationDialog(
                pendingAction?.title ?? "Confirm Action",
                isPresented: Binding(
                    get: { pendingAction != nil },
                    set: { if !$0 { pendingAction = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let action = pendingAction {
                    Button(action.title, role: action.action == .revokeCertificate ? .destructive : nil) {
                        let consent = AccountMutationConsent(
                            action: action.action,
                            summary: action.summary,
                            ownerConfirmed: true,
                            confirmedAt: Date()
                        )
                        Task { await action.perform(consent) }
                    }
                    Button("Cancel", role: .cancel) { pendingAction = nil }
                }
            } message: {
                Text(pendingAction?.summary ?? "")
            }
            .task {
                await viewModel.refreshLedger()
            }
        }
        .tint(Color.accountAction)
    }

    private var signedOutSection: some View {
        Section("Apple Account") {
            TextField("Account identifier (e.g. name@example.com)", text: $accountLabel)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.emailAddress)
                #endif
                .autocorrectionDisabled()
            Toggle("I confirm initiating this sign-in session", isOn: $confirmedSignIn)
            Button("Sign In") {
                let trimmed = accountLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                let ref = AccountRef(id: trimmed.lowercased(), displayLabel: trimmed)
                let consent = AccountMutationConsent(
                    action: .signIn,
                    summary: "Sign in as \(trimmed)",
                    ownerConfirmed: confirmedSignIn,
                    confirmedAt: Date()
                )
                Task { await viewModel.signIn(account: ref, consent: consent) }
            }
            .disabled(accountLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || viewModel.isBusy)
        }
    }

    private var twoFactorSection: some View {
        Section("Two-Factor Verification") {
            TextField("6-digit verification code", text: $twoFactorCode)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
            Button("Verify Code") {
                let code = twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines)
                Task { await viewModel.submitTwoFactor(code: code) }
            }
            .disabled(twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || viewModel.isBusy)
        }
    }

    @ViewBuilder
    private func signedInSections(session: AccountSessionRef) -> some View {
        Section("Session") {
            LabeledContent("Account", value: session.account.displayLabel)
            LabeledContent("Expires", value: session.expiresAt.formatted(date: .abbreviated, time: .shortened))
            if !viewModel.teams.isEmpty {
                Picker("Team", selection: $viewModel.selectedTeamID) {
                    ForEach(viewModel.teams) { team in
                        Text("\(team.name) (\(team.id))").tag(String?.some(team.id))
                    }
                }
            }
            Button("Sign Out", role: .destructive) {
                viewModel.signOut()
            }
        }

        if let snapshot = viewModel.snapshot {
            Section("App ID Capacity") {
                LabeledContent("Registered App IDs", value: "\(snapshot.identifiers.count)")
                if let remaining = snapshot.remaining {
                    LabeledContent("Remaining in 7-Day Window", value: "\(remaining)")
                } else {
                    LabeledContent("Remaining in 7-Day Window", value: "Unknown")
                }
                LabeledContent("Snapshot Age", value: snapshot.takenAt.formatted(date: .omitted, time: .standard))
            }
        }

        Section("Signing Certificates") {
            if viewModel.certificates.isEmpty {
                Text("No certificates on this team.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(viewModel.certificates, id: \.certificateSerial) { cert in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(cert.certificateSerial)
                            .font(.subheadline.monospaced().weight(.medium))
                        Text("Expires \(cert.expiresAt.formatted(date: .abbreviated, time: .shortened)) · \(cert.keyReference)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Revoke Certificate", role: .destructive) {
                            pendingAction = PendingConsent(
                                action: .revokeCertificate,
                                title: "Revoke Certificate",
                                summary: "Revoke certificate \(cert.certificateSerial) on team \(cert.team)?",
                                perform: { consent in
                                    await viewModel.revokeCertificate(serial: cert.certificateSerial, consent: consent)
                                }
                            )
                        }
                        .font(.caption)
                    }
                }
            }

            Button("Request Certificate") {
                pendingAction = PendingConsent(
                    action: .createCertificate,
                    title: "Request Certificate",
                    summary: "Create a signing certificate reference on the selected team?",
                    perform: { consent in
                        await viewModel.createCertificate(
                            keyReference: "keychain:continuum-\(UUID().uuidString.prefix(8))",
                            consent: consent
                        )
                    }
                )
            }
            .disabled(viewModel.isBusy)
        }
    }
}
