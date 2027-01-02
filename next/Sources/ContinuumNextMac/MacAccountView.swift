import AccountEngine
import AccountUI
import AppleSignIn
import AppKit
import ContinuumCore
import MacSigningAdapter
import SwiftUI

/// The real account backend stays absent from normal builds. A development build
/// can use the owner's running local v3 server, without importing the phone's key.
@MainActor
struct MacAccountView: View {
    @ObservedObject var workspace: MacWorkspace
    @State private var port = "6971"
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Apple Account").font(.title.bold())
                #if CONTINUUM_ENABLE_MAC_ACCOUNT_TRIAL
                if let coordinator = workspace.accountCoordinator {
                    MacAccountTrialView(workspace: workspace, coordinator: coordinator, model: coordinator.model)
                } else {
                    Text("Connect only to your own running v3 sign-in server on this Mac. No public fallback.")
                    TextField("Local server port", text: $port)
                    Button("Prepare account trial") {
                        if let value = Int(port), (1...65535).contains(value) {
                            workspace.accountCoordinator = try? MacAccountCoordinator(port: value)
                        }
                    }.disabled(Int(port).map { !(1...65535).contains($0) } ?? true)
                }
                #else
                Text("Account integration is installed. Live sign-in is locked until the Mac account trial is qualified.")
                #endif
                Text("The existing Signing tab remains available. No certificates are created or revoked.")
                    .foregroundStyle(.secondary)
            }.padding(24).frame(maxWidth: 940, alignment: .leading)
        }
    }
}

@MainActor
final class MacAccountCoordinator {
    let model: AccountViewModel
    let portal: AppleAccountPortal
    let attemptDirectory: URL
    init(port: Int) throws {
        guard let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw AccountError.unreadable
        }
        let folder = root.appendingPathComponent("ContinuumNext/mac-account-trial", isDirectory: true)
        let transport = try MacAccountTransport(port: port)
        let server = PrivateSignInServer(origin: transport.origin, transport: transport,
                                         storage: MacTrialMachineIdentity()) { url in try await transport.channel(url) }
        let portal = AppleAccountPortal(transport: transport, server: server) { _ in
            await MainActor.run {
                let alert = NSAlert()
                alert.messageText = "Sign in to Apple"
                alert.informativeText = "Enter your Apple Account password. It is not saved."
                let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
                alert.accessoryView = field
                alert.addButton(withTitle: "Sign In")
                alert.addButton(withTitle: "Cancel")
                alert.window.initialFirstResponder = field
                let reply = alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
                field.stringValue = ""
                return reply
            }
        }
        self.portal = portal
        attemptDirectory = folder.appendingPathComponent("profile-attempts", isDirectory: true)
        model = AccountViewModel(engine: AccountEngine(portalClient: portal,
            ledger: AccountLedgerStore(fileURL: folder.appendingPathComponent("ledger.json")),
            attemptGuard: SignInAttemptGuard(fileURL: folder.appendingPathComponent("attempt.json"))))
    }
}

@MainActor
private struct MacAccountTrialView: View {
    @ObservedObject var workspace: MacWorkspace
    let coordinator: MacAccountCoordinator
    @ObservedObject var model: AccountViewModel
    @State private var email = ""
    @State private var code = ""
    @State private var confirm = false
    @State private var fetching = false
    @State private var message = ""
    @State private var bootstrapCheck: MacBootstrapAccountCheck?
    @State private var provisioningCheck: MacBootstrapProvisioningCheck?
    @State private var confirmProvisioning = false
    @State private var recoveryPhase: MacBootstrapRecovery.Phase?

    var body: some View {
        GroupBox("Supervised account trial") {
            VStack(alignment: .leading, spacing: 12) {
                if let session = model.session {
                    Text("Signed in · expires \(session.expiresAt.formatted())")
                    Picker("Team", selection: $model.selectedTeamID) {
                        Text("Select team").tag(String?.none)
                        ForEach(model.teams) { team in Text(team.name).tag(Optional(team.id)) }
                    }
                    Button("Sign Out") { bootstrapCheck = nil; provisioningCheck = nil; Task { await model.signOutAndWait() } }.disabled(model.isBusy || fetching)
                    if let plan = workspace.bootstrapReview,
                       plan.pin == workspace.bundledPhone?.pin,
                       workspace.chosen?.id == plan.device, workspace.transport == .usb {
                        Text("Continuum setup · \(plan.parts.count) planned App ID(s)")
                        Button("Check App ID availability") { checkBootstrap(plan) }
                            .disabled(fetching || model.isBusy || model.selectedTeamID != plan.team)
                        if let check = bootstrapCheck {
                            Text("Missing App IDs: \(check.missing.count) · Remaining: \(check.remaining.map { String($0) } ?? "unknown")")
                            ForEach(check.missing, id: \.self) { Text($0).font(.caption) }
                            Text(check.canFitAppIDs ? "App ID capacity check passed (not install readiness)." : "App ID capacity or pending requests require review.")
                                .foregroundStyle(.secondary)
                            if !check.unsettled.isEmpty { Text("Unsettled App ID requests: \(check.unsettled.count)") }
                        }
                        Text("App ID capacity is separate from active app slots.")
                            .font(.caption).foregroundStyle(.secondary)
                        #if CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL && CONTINUUM_ENABLE_MAC_ACCOUNT_TRIAL
                        Button("Check certificate, device and profile eligibility") { checkProvisioning(plan) }
                            .disabled(fetching || model.isBusy || model.selectedTeamID != plan.team || !plan.pin.hostedGroupContract)
                        if let checked = provisioningCheck, sameSelection(checked.plan, session: session) {
                            Text(checked.capacity.missing.isEmpty ? "Existing App ID found." : "One new App ID required: " + checked.identifier)
                            Text("Existing certificate and registered USB device matched. No app has been installed.").font(.caption)
                            if recoveryPhase == .newRequest {
                                Button("Review profile request…") { confirmProvisioning = true }
                                    .disabled(fetching || model.isBusy || !checked.capacity.canFitAppIDs)
                            } else if recoveryPhase == .registrationReserved, MacBootstrapProvisioning.canResume(checked, phase: .registrationReserved) {
                                Text("Previous App ID now confirmed. No profile request was reserved.")
                                Button("Resume with existing App ID…") { confirmProvisioning = true }
                                    .disabled(fetching || model.isBusy)
                            } else {
                                Text("Prior request remains reserved. Try Restore saved profile in Setup. If none is available, reconcile manually; no retry or new registration.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        #endif
                    }
                    if let request = workspace.accountRenewalRequest {
                        Text("Reviewed fixture: \(request.review.part.installedIdentifier)")
                        Button("Review profile request…") { confirm = true }
                            .disabled(fetching || model.isBusy || model.selectedTeamID != request.review.profile.metadata.team)
                    } else {
                        Text("In Signing, match the existing Sentinel profile and certificate, then choose Get renewed profile.")
                    }
                } else if model.pendingTwoFactorChallengeID != nil {
                    TextField("Apple verification code", text: $code)
                    Button("Verify") {
                        let value = code; code = ""
                        Task { await model.submitTwoFactor(code: value) }
                    }.disabled(model.isBusy || code.count != 6)
                } else {
                    TextField("Apple Account email", text: $email)
                    Button("Sign In…") {
                        let account = email.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task { await model.signIn(account: AccountRef(id: account.lowercased(), displayLabel: account),
                          consent: AccountMutationConsent(action: .signIn, summary: "Explicit Mac sign-in trial", ownerConfirmed: true, confirmedAt: Date())) }
                    }.disabled(model.isBusy || email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if model.isBusy || fetching { ProgressView() }
                if let notice = model.noticeMessage { Text(notice).foregroundStyle(.secondary) }
                if let diagnostic = model.diagnostic { Text(diagnostic.title).foregroundStyle(.secondary) }
                if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
                Text("This trial keeps the session and machine identity in memory only. Fetching a profile never signs or installs an app.")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(8).disabled(fetching)
        }
        .onAppear { workspace.setupAccountTeam = model.session == nil ? nil : model.selectedTeamID }
        .onChange(of: model.selectedTeamID) { selected in
            workspace.setupAccountTeam = model.session == nil ? nil : selected
            bootstrapCheck = nil; provisioningCheck = nil
        }
        .onChange(of: model.session) { session in
            workspace.setupAccountTeam = session == nil ? nil : model.selectedTeamID
            bootstrapCheck = nil; provisioningCheck = nil
        }
        .onChange(of: workspace.selectedDevice) { _ in bootstrapCheck = nil; provisioningCheck = nil }
        .onChange(of: workspace.bootstrapReview?.report.digest) { _ in bootstrapCheck = nil; provisioningCheck = nil }
        .confirmationDialog("Request the first Continuum profile?", isPresented: $confirmProvisioning, presenting: provisioningCheck) { checked in
            Button(checked.capacity.missing.isEmpty ? "Fetch profile" : "Register one App ID and fetch profile") { acquireProvisioning(checked) }
            Button("Cancel", role: .cancel) {}
        } message: { checked in
            Text("For " + checked.identifier + ". " + (checked.capacity.missing.isEmpty ?
                "Uses the existing App ID." : "May consume one of your available App IDs.") +
                " Uses only the existing certificate and registered device. The verified profile is saved privately on this Mac for recovery. No signing, installation or certificate changes.")
        }
        .confirmationDialog("Fetch a later profile for the existing Sentinel App ID?", isPresented: $confirm) {
            Button("Fetch profile") { fetch() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Uses the selected team, existing certificate and existing device. No new App ID or certificate.") }
    }

    private func sameSelection(_ plan: MacBootstrapReview, session: AccountSessionRef) -> Bool {
        guard let current = workspace.bootstrapReview else { return false }
        return MacBootstrapProvisioning.samePlan(current, plan) &&
            workspace.bundledPhone?.pin == plan.pin && workspace.chosen?.id == plan.device &&
            workspace.transport == .usb && model.session == session && model.selectedTeamID == plan.team
    }

    private func checkProvisioning(_ plan: MacBootstrapReview) {
        #if CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL && CONTINUUM_ENABLE_MAC_ACCOUNT_TRIAL
        guard !fetching, !model.isBusy, let session = model.session, sameSelection(plan, session: session) else { return }
        fetching = true; provisioningCheck = nil; recoveryPhase = nil; message = ""
        Task {
            defer { fetching = false }
            do {
                let checked = try await MacBootstrapProvisioning.check(plan: plan, session: session, engine: model.engine, portal: coordinator.portal)
                guard sameSelection(plan, session: session) else { return }
                let phase = try MacBootstrapRecovery.phase(identifier: checked.identifier, team: plan.team,
                    directory: MacBootstrapRecovery.directory())
                recoveryPhase = phase
                provisioningCheck = checked
                message = phase == .newRequest && checked.capacity.canFitAppIDs ? "Ready for a separate profile request confirmation." :
                    "Review the request or recovery status before continuing."
            } catch { message = "Existing certificate, registered USB device or complete account capacity could not be confirmed." }
        }
        #endif
    }

    private func acquireProvisioning(_ checked: MacBootstrapProvisioningCheck) {
        #if CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL && CONTINUUM_ENABLE_MAC_ACCOUNT_TRIAL
        guard !fetching, !model.isBusy, let session = model.session, sameSelection(checked.plan, session: session) else { return }
        guard let phase = recoveryPhase,
              phase == .newRequest || MacBootstrapProvisioning.canResume(checked, phase: phase) else { return }
        let resume = phase == .registrationReserved
        fetching = true; provisioningCheck = nil; recoveryPhase = nil; message = ""; workspace.bootstrapSigningReview = nil
        let now = Date()
        let registration = checked.capacity.missing.isEmpty ? nil : AccountMutationConsent(action: .registerAppID,
            summary: checked.identifier, ownerConfirmed: true, confirmedAt: now)
        let profile = AccountMutationConsent(action: .provisionProfile, summary: checked.identifier, ownerConfirmed: true, confirmedAt: now)
        Task {
            defer { fetching = false }
            do {
                let review = try await MacBootstrapProvisioning.acquire(review: checked, engine: model.engine, portal: coordinator.portal,
                    registration: registration, profileConsent: profile,
                    directory: MacBootstrapRecovery.directory(), resume: resume) {
                        sameSelection(checked.plan, session: session)
                    }
                guard sameSelection(review.plan, session: session) else { return }
                workspace.bootstrapSigningReview = review
                workspace.selectedTab = .setup
                message = "Profile verified and saved privately on this Mac. Review before signing."
            } catch {
                message = "Profile acquisition was not confirmed. No signing or install occurred. An App ID may have been registered; reserved requests require reconciliation before retry."
            }
        }
        #endif
    }

    private func checkBootstrap(_ plan: MacBootstrapReview) {
        guard !fetching, let session = model.session, model.selectedTeamID == plan.team,
              workspace.chosen?.id == plan.device, workspace.transport == .usb else { return }
        fetching = true; bootstrapCheck = nil; message = ""
        Task {
            defer { fetching = false }
            do {
                let snapshot = try await model.engine.portalSnapshot(session: session, team: plan.team, at: Date())
                let pending = try await model.engine.ledger.openRequests()
                let check = try MacBootstrapWorkflow.accountCheck(parts: plan.parts, team: plan.team, snapshot: snapshot, pending: pending, now: Date())
                guard workspace.bootstrapReview?.report.digest == plan.report.digest,
                      workspace.bootstrapReview?.team == plan.team,
                      workspace.chosen?.id == plan.device, workspace.transport == .usb,
                      model.selectedTeamID == plan.team, model.session == session else {
                    message = "Selection changed. Check again."; return
                }
                bootstrapCheck = check
            } catch { message = "The account capacity could not be confirmed." }
        }
    }

    private func fetch() {
        guard !fetching, let request = workspace.accountRenewalRequest,
              let session = model.session, let team = model.selectedTeamID,
              workspace.package?.digest == request.review.source,
              workspace.chosen?.id == request.device, workspace.transport == request.transport else { return }
        fetching = true; message = ""; workspace.accountRenewedProfile = nil
        Task {
            defer { fetching = false }
            do {
                let profile = try await MacAccountRenewal.fetch(request: request, session: session, team: team,
                    engine: model.engine, portal: coordinator.portal,
                    consent: AccountMutationConsent(action: .provisionProfile, summary: "Renew previously reviewed Sentinel profile", ownerConfirmed: true, confirmedAt: Date()), attemptDirectory: coordinator.attemptDirectory)
                guard let report = workspace.package, report.digest == request.review.source,
                      workspace.chosen?.id == request.device, workspace.transport == request.transport,
                      workspace.accountRenewalRequest?.review.profileDigest == request.review.profileDigest else {
                    message = "Selection changed. No profile was passed to Signing."; return
                }
                _ = try MacSigningWorkflow.review(report: report, identity: request.review.identity, profile: profile)
                workspace.accountRenewedProfile = profile
                workspace.selectedTab = .signing
                message = "Later profile verified against the selected certificate. Review before signing."
            } catch {
                message = "The profile request was not confirmed. Nothing was signed or installed. A reserved request cannot be repeated until separately reconciled."
            }
        }
    }
}
