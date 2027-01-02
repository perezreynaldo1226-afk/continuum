// Account: Continuum signs in to the owner's Apple Account itself, through the private sign-in server, and fetches
// profiles with no Mac and no Xcode. The password goes only to the sign-in (never kept); the session lives in
// memory until Continuum closes. A new App ID is made only after the owner confirms it.

import AccountEngine
import AppleSignIn
import ContinuumCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AccountModel: ObservableObject {
    enum Phase: Equatable { case signedOut, working(String), needsCode(CodeDelivery, String?), signedIn }

    @Published var server: SignInServerFile? = SignInKeychain.serverFile()
    @Published var phase = Phase.signedOut
    @Published var problem: String?
    @Published var team: AppleTeam?
    @Published var name = ""
    @Published var certificates: [AppleCertificate] = []
    @Published var selectedCertificateSerial: String?
    @Published var profiles: [String: ProfileMetadata] = [:]
    @Published var missingAppID: String?
    @Published var device = AccountModel.ownDevice() ?? ""

    private var signIn: AppleAccountSignIn?
    private var services: AppleDeveloperServices?
    private var connection: SignInServerConnection?
    private var anisette: PrivateSignInServer?
    private var activeEmail: String?
    private let sessionStore = KeychainAppleSessionStore()
    private static let lastEmailKey = "org.continuum.next.lastAccountEmail"

    static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Profiles", isDirectory: true)

    /// This iPhone's UDID, from Continuum's own profile (a development profile lists the devices it's for).
    static func ownDevice() -> String? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"), let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)), let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
              let devices = plist["ProvisionedDevices"] as? [String], devices.count == 1 else { return nil }
        return devices[0]
    }

    func importServer(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let raw = try Data(contentsOf: url)
            let file = try SignInServerFile.read(raw)
            try SignInKeychain.save(file, raw: raw)
            server = file; problem = nil
            connection = nil; anisette = nil
        } catch let p as SignInServerFile.Problem { problem = p.words } catch { problem = "The file couldn't be read." }
    }

    private func connect() throws -> (SignInServerConnection, PrivateSignInServer) {
        if let connection, let anisette { return (connection, anisette) }
        guard let server else { throw SignInServerFile.Problem.notTheFile }
        let c = SignInServerConnection(file: server)
        guard c.hasDeviceCertificate else { throw SignInServerFile.Problem.certificate }
        let a = PrivateSignInServer(origin: server.origin, transport: c, storage: KeychainMachineIdentity()) { [c] url in try await c.channel(url) }
        connection = c; anisette = a
        return (c, a)
    }

    static func words(_ error: Error) -> String {
        switch error {
        case let p as SignInProblem: return p.words
        case let p as DeveloperServicesProblem: return p.words
        case let p as PrivateServerProblem: return p.words
        case let p as SignInServerFile.Problem: return p.words
        case AccountError.consentRequired: return "That needs your confirmation first."
        default: return "Something went wrong (\(error.localizedDescription))."
        }
    }

    func begin(account: String, password: String) async {
        problem = nil; phase = .working("Signing in…")
        activeEmail = account
        do {
            let (c, a) = try connect()
            let s = AppleAccountSignIn(transport: c, server: a)
            signIn = s
            try await handle(try await s.begin(account: account, password: password))
        } catch { fail(error) }
    }

    func submit(_ code: String) async {
        guard let signIn else { return }
        problem = nil; phase = .working("Checking the code…")
        do { try await handle(try await signIn.submit(code: code)) } catch { fail(error) }
    }

    private func fail(_ error: Error) { problem = Self.words(error); phase = .signedOut; signIn = nil }

    private func handle(_ step: SignInStep) async throws {
        switch step {
        case .needsCode(let delivery, let note): phase = .needsCode(delivery, note)
        case .signedIn(let session):
            if let email = activeEmail, !email.isEmpty {
                let label = session.name.isEmpty ? email : session.name
                do {
                    try sessionStore.save(StoredAppleSession(account: AccountRef(id: email, displayLabel: label), session: session))
                    HostEntry.settings.set(email, forKey: Self.lastEmailKey)
                } catch {
                    problem = "Signed in, but the session couldn't be saved to Keychain; you may need to sign in again next launch."
                }
            }
            try await activateSession(session)
        }
    }

    private func activateSession(_ session: AppleDeveloperSession) async throws {
        let (c, a) = try connect()
        let s = AppleDeveloperServices(session: session, transport: c, server: a)
        phase = .working("Reading your Apple Account…")
        let teams = try await s.teams()
        guard let first = teams.first else { throw DeveloperServicesProblem.appleChanged("no team") }
        let certs = (try? await s.certificates(team: first.id)) ?? []
        services = s; team = first; name = session.name; signIn = nil
        certificates = certs
        if selectedCertificateSerial == nil || !certs.contains(where: { $0.serial == selectedCertificateSerial }) {
            selectedCertificateSerial = certs.first?.serial
        }
        phase = .signedIn
    }

    func restoreSessionIfAvailable() async {
        guard server != nil, phase == .signedOut,
              let email = HostEntry.settings.string(forKey: Self.lastEmailKey),
              let stored = try? sessionStore.load(accountEmail: email) else { return }
        let session = stored.developerSession
        if let expires = session.expires, expires <= Date() {
            try? sessionStore.delete(accountEmail: email)
            HostEntry.settings.removeObject(forKey: Self.lastEmailKey)
            return
        }
        activeEmail = email
        do {
            try await activateSession(session)
        } catch {
            phase = .signedOut
        }
    }

    func signOut() {
        if let email = activeEmail ?? HostEntry.settings.string(forKey: Self.lastEmailKey) {
            try? sessionStore.delete(accountEmail: email)
        }
        HostEntry.settings.removeObject(forKey: Self.lastEmailKey)
        activeEmail = nil
        services = nil; team = nil; certificates = []; selectedCertificateSerial = nil; profiles = [:]; phase = .signedOut
    }

    func installed(_ app: String) -> String? { team.map { "\(app).\($0.id)" } }

    /// Fetches the profile for `app`'s installed App ID on this iPhone; makes the App ID only with `confirmed`.
    func fetch(_ app: String, confirmed: Bool = false) async {
        guard let services, let team, let identifier = installed(app) else { return }
        guard !device.isEmpty else { problem = "This iPhone's ID isn't known yet."; return }
        problem = nil; missingAppID = nil; phase = .working("Getting the profile…")
        defer { if case .working = phase { phase = .signedIn } }
        let consent = confirmed ? AccountMutationConsent(action: .registerAppID, summary: "Make the App ID \(identifier)", ownerConfirmed: true, confirmedAt: Date()) : nil
        do {
            let fetched = try await services.profile(team: team.id, identifier: identifier, deviceUDID: device, consent: consent)
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            try fetched.file.write(to: Self.folder.appendingPathComponent(identifier + ".mobileprovision"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            profiles[app] = fetched.metadata
        } catch DeveloperServicesProblem.appIDMissing {
            missingAppID = app
        } catch { problem = Self.words(error) }
    }
}

struct AccountView: View {
    @StateObject private var model = AccountModel()
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var importing = false
    @State private var confirmApp: String?

    static let apps: [(id: String, name: String)] = [("org.continuum.next.sentinel", "Sentinel"), ("org.continuum.next", "Continuum")]

    var body: some View {
        NavigationStack {
            Form {
                if let problem = model.problem {
                    Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                }
                serverSection
                if model.server != nil { accountSection }
                if model.phase == .signedIn { profileSection }
            }
            .navigationTitle("Account")
            .task { await model.restoreSessionIfAvailable() }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json, .data]) { result in
                if case .success(let url) = result { model.importServer(url) }
            }
            .confirmationDialog("Make an App ID?", isPresented: Binding(get: { confirmApp != nil }, set: { if !$0 { confirmApp = nil } }), titleVisibility: .visible) {
                Button("Make App ID") { if let app = confirmApp { Task { await model.fetch(app, confirmed: true) } }; confirmApp = nil }
                Button("Cancel", role: .cancel) { confirmApp = nil }
            } message: {
                Text("\(confirmApp.flatMap(model.installed) ?? "") doesn't exist yet. Making it uses one of the 10 App IDs a free Apple Account gets each week.")
            }
        }
    }

    private var serverSection: some View {
        Section {
            if let server = model.server {
                LabeledContent("Sign-in server", value: "\(server.origin.host ?? "")")
                Button("Replace Server File…") { importing = true }
            } else {
                Text("Continuum signs in through your own sign-in server. Import the server file your Mac made for this iPhone.")
                Button("Import Server File…") { importing = true }
            }
        } header: { Text("Sign-in server") }
    }

    @ViewBuilder private var accountSection: some View {
        Section {
            switch model.phase {
            case .signedOut:
                TextField("Apple Account email", text: $email).textContentType(.username).keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $password).textContentType(.password)
                Button("Sign In") {
                    let typed = password; password = ""
                    Task { await model.begin(account: email.trimmingCharacters(in: .whitespaces), password: typed) }
                }.disabled(email.isEmpty || password.isEmpty)
            case .working(let what):
                HStack { ProgressView(); Text(what) }
            case .needsCode(let delivery, let note):
                Text(Self.prompt(delivery))
                if let note { Text(note).foregroundStyle(.red) }
                TextField("6-digit code", text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode)
                Button("Continue") { let typed = code; code = ""; Task { await model.submit(typed) } }.disabled(code.count != 6)
            case .signedIn:
                LabeledContent("Signed in", value: model.name)
                if let team = model.team { LabeledContent("Account type", value: team.isFree ? "Free" : "Developer Program") }
                if !model.certificates.isEmpty {
                    Picker("Signing certificate", selection: $model.selectedCertificateSerial) {
                        ForEach(model.certificates, id: \.serial) { cert in
                            Text("\(cert.name) (\(cert.serial))").tag(Optional(cert.serial))
                        }
                    }
                } else {
                    LabeledContent("Signing certificate", value: "None on team (preserve / transfer from Mac)")
                }
                Button("Sign Out", role: .destructive) { model.signOut() }
            }
        } header: { Text("Apple Account") } footer: {
            if model.phase == .signedOut { Text("Your password goes straight to Apple's sign-in and isn't stored.") }
        }
    }

    private var profileSection: some View {
        Section {
            if AccountModel.ownDevice() == nil {
                TextField("This iPhone's ID (UDID)", text: $model.device).textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            ForEach(Self.apps, id: \.id) { app in
                HStack {
                    VStack(alignment: .leading) {
                        Text(app.name)
                        if let p = model.profiles[app.id] {
                            Text("Profile until \(p.expiresAt.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                        } else if model.missingAppID == app.id {
                            Text("No App ID yet").font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Spacer()
                    if model.missingAppID == app.id {
                        Button("Make App ID…") { confirmApp = app.id }
                    } else {
                        Button(model.profiles[app.id] == nil ? "Get Profile" : "Again") { Task { await model.fetch(app.id) } }
                    }
                }
            }
        } header: { Text("Profiles") } footer: { Text("Fetched from Apple for this iPhone. No Xcode needed.") }
    }

    static func prompt(_ delivery: CodeDelivery) -> String {
        switch delivery {
        case .appleDevices: return "Enter the code shown on your other Apple devices."
        case .text(let to): return "Enter the code texted to \(to)."
        case .call(let to): return "Enter the code Apple reads out on a call to \(to)."
        }
    }
}
