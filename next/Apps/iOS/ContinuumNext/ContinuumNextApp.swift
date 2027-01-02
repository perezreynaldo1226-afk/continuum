// Continuum Next for iPhone: the first host. The Library (import from Files, repositories, updates) is Gemini's
// LibraryUI over the shared engines; Hosted runs apps inside Continuum, each with its own data; Engines lists what
// each engine can do. Nothing here signs, installs or uses an account yet.

import AccountEngine
import AccountUI
import ConnectEngine
import ContainerEngine
import ContainerRuntime
import ContinuumCore
import ContinuumLifecycle
import ContinuumPackage
import DataEngine
import LibraryEngine
import LibraryUI
import LocalAuthentication
import RenewalEngine
import Security
import SigningEngine
import SwiftUI

/// Before any of Continuum's own interface: if a hosted app was asked for, it runs instead, in this process.
@main
enum HostEntry {
    static let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    static let hosted = HostedStore(root: root)
    static let problems = root.appendingPathComponent("Problems", isDirectory: true)
    /// Continuum's own settings. Taken at launch: while an app is hosted, UserDefaults.standard is that app's.
    static let settings = UserDefaults.standard
    /// The hosted app running in this launch, if any: Continuum's screens can be shown over it.
    @MainActor static var running: HostedApp?

    static func main() {
        let app = hosted.takeLaunch()
        _ = settings
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let running = app.map { "\($0.name) (\($0.bundleIdentifier)), hosted in Continuum \(version)" } ?? "Continuum \(version)"
        CrashLog.start(in: problems, running: running)
        #if targetEnvironment(simulator)
        // Simulator only, to check problem reports: CONTINUUM_CRASH_TEST=1 ends this run with a failed check.
        if ProcessInfo.processInfo.environment["CONTINUUM_CRASH_TEST"] == "1" {
            let empty: [Int] = []
            print("Crash test: reading an empty list")
            _ = empty[0]
        }
        // Simulator only, to check on-device signing: CONTINUUM_IDENTITY_TEST=<folder> imports the throwaway
        // identity there, signs the unsigned app there with it, removes the identity and writes what happened.
        if let folder = ProcessInfo.processInfo.environment["CONTINUUM_IDENTITY_TEST"] {
            IdentitySelfTest.run(URL(fileURLWithPath: folder))
            exit(0)
        }
        // Simulator only, to check removal: CONTINUUM_REMOVE=<id> removes that hosted app with its data, then quits.
        if let id = ProcessInfo.processInfo.environment["CONTINUUM_REMOVE"].flatMap(UUID.init(uuidString:)) {
            if let target = hosted.apps().first(where: { $0.id == id }) { try? hosted.remove(target) }
            exit(0)
        }
        // Simulator only, to check hosted keychains: CONTINUUM_KEYCHAIN_MARK=1 puts a marker secret in Continuum's
        // own keychain group before anything is hosted; a hosted app must not be able to read it.
        if ProcessInfo.processInfo.environment["CONTINUUM_KEYCHAIN_MARK"] == "1" {
            SecItemAdd([kSecClass: kSecClassGenericPassword, kSecAttrService: "org.continuum.next.marker", kSecAttrAccount: "continuum",
                        kSecValueData: Data("continuum-secret".utf8)] as CFDictionary, nil)
        }
        #endif
        if let app {
            // From here this launch may run code that isn't Continuum's: the signing identity stays out of reach.
            IdentityStore.lockForHostedCode()
            do {
                let loaded = try HostedRuntime.load(app, store: hosted)
                MainActor.assumeIsolated {
                    HostEntry.running = app
                    // Made now, while Continuum's own folders and settings are still in place.
                    let library = LibraryHost.make()
                    HostedRuntime.continuumScreen = { resume in
                        UIHostingController(rootView: ContinuumTabs(library: library, resume: resume))
                    }
                }
                HostedRuntime.run(app, store: hosted, loaded: loaded)
            } catch {
                // Continuum starts as usual and says why.
                let reason = (error as? HostedRuntime.Failure)?.reason ?? "\(app.name) couldn't start."
                CrashLog.note("Couldn't start \(app.name)", reason, running: running)
                settings.set(reason, forKey: "hostedFailure")
            }
        }
        ContinuumNextApp.main()
    }
}

struct ContinuumNextApp: App {
    @StateObject private var library = LibraryHost.make()
    @StateObject private var account = AccountHost.make()
    @State private var tab = "library"
    @State private var crash: CrashLog.Report?

    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                LibraryRootView(viewModel: library).tabItem { Label("Library", systemImage: "square.stack") }.tag("library")
                HostedView(library: library).tabItem { Label("Hosted", systemImage: "shippingbox") }.tag("hosted")
                AccountRootView(viewModel: account).tabItem { Label("Account", systemImage: "person.crop.circle") }.tag("account")
                EnginesView().tabItem { Label("Engines", systemImage: "gearshape.2") }.tag("engines")
            }
            .alert(crash.map { "Closed unexpectedly: \($0.code)" } ?? "", isPresented: Binding(get: { crash != nil }, set: { if !$0 { crash = nil } })) {
                Button("Copy Report") { UIPasteboard.general.string = crash?.text; crash = nil }
                Button("OK", role: .cancel) { crash = nil }
            } message: {
                Text("While running \(crash?.running ?? ""). The report is kept in Engines › Problem reports; copy it to pass it on.")
            }
            .onAppear { crash = CrashLog.unseen(in: HostEntry.problems).first }
            #if targetEnvironment(simulator)
            // Simulator only, for demonstrations: CONTINUUM_IMPORT=path1:path2 imports those files at launch,
            // CONTINUUM_TAB=engines shows the Engines tab, CONTINUUM_HOST=1 prepares every Library app that can be
            // hosted and asks for the first to run at the next launch.
            .task {
                let environment = ProcessInfo.processInfo.environment
                await library.reload()
                for path in (environment["CONTINUUM_IMPORT"] ?? "").split(separator: ":") {
                    _ = await library.importPackage(from: URL(fileURLWithPath: String(path)))
                }
                if environment["CONTINUUM_HOST"] == "1" {
                    for entry in library.entries { try? await HostedView.prepare(entry, library: library) }
                    if let first = HostEntry.hosted.apps().first { try? HostEntry.hosted.requestLaunch(first) }
                }
                if let wanted = environment["CONTINUUM_TAB"] { tab = wanted }
            }
            #endif
        }
    }
}

// MARK: Hosted

/// Continuum's screens over a running hosted app (from its switcher): the app keeps running underneath, and
/// Resume goes straight back to it.
struct ContinuumTabs: View {
    @ObservedObject var library: LibraryViewModel
    let resume: () -> Void
    @State private var tab = "hosted"

    var body: some View {
        TabView(selection: $tab) {
            LibraryRootView(viewModel: library).tabItem { Label("Library", systemImage: "square.stack") }.tag("library")
            HostedView(library: library, resume: resume).tabItem { Label("Hosted", systemImage: "shippingbox") }.tag("hosted")
            EnginesView().tabItem { Label("Engines", systemImage: "gearshape.2") }.tag("engines")
        }
        .safeAreaInset(edge: .top) {
            if let running = HostEntry.running {
                Button(action: resume) {
                    Label("Resume \(running.name)", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large).padding(.horizontal).padding(.bottom, 4)
                .accessibilityHint("Goes back to \(running.name), as you left it")
            }
        }
    }
}

struct HostedView: View {
    @ObservedObject var library: LibraryViewModel
    /// Set when shown over a running hosted app: that app's button resumes it.
    var resume: (() -> Void)? = nil
    @State private var apps = HostEntry.hosted.apps()
    @State private var problem = HostEntry.settings.string(forKey: "hostedFailure")
    @State private var starting: HostedApp?
    @State private var preparing: UUID?

    /// Prepares a Library app to run inside Continuum, with an empty data folder of its own.
    /// Unpacks (and, when needed, converts) the Library's copy away from the main thread, so a large app doesn't
    /// freeze the screen.
    static func prepare(_ entry: CatalogEntry, library: LibraryViewModel) async throws {
        guard !HostEntry.hosted.apps().contains(where: { $0.id == entry.id }) else { return }
        guard let package = library.importer.stagedURL(for: entry) else { throw EngineError(.container, .invalidPackage, "The Library has no copy of it.") }
        let id = entry.id, source = entry.record.source
        try await Task.detached(priority: .userInitiated) {
            let report = try ContainerEngine().inspect(package)
            guard report.digest == source else { throw EngineError(.container, .invalidPackage, "The Library's copy changed.") }
            _ = try HostEntry.hosted.prepare(package, report: report, id: id)
        }.value
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(apps) { app in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.name).font(.headline)
                                Text(app.bundleIdentifier).font(.footnote.monospaced()).foregroundStyle(.secondary)
                                let limits = HostEntry.hosted.limits(app)
                                if !limits.isEmpty {
                                    Label {
                                        Text("Inside Continuum: " + limits.joined(separator: " "))
                                    } icon: { Image(systemName: "exclamationmark.triangle") }
                                        .font(.caption).foregroundStyle(.orange)
                                }
                            }
                            Spacer()
                            if let resume, app.id == HostEntry.running?.id {
                                Button("Resume", action: resume).buttonStyle(.borderedProminent)
                            } else {
                                Button("Run") { starting = app }.buttonStyle(.borderedProminent)
                            }
                        }
                    }
                    .onDelete { offsets in
                        for app in offsets.map({ apps[$0] }) { try? HostEntry.hosted.remove(app) }
                        apps = HostEntry.hosted.apps()
                    }
                } footer: {
                    Text("Each app runs inside Continuum with its own data, apart from Continuum's and every other app's. Removing one deletes its data.\n\nWhile an app runs, the Continuum button sits at the screen edge and shrinks to a thin line; tap it to bring it back, tap again for Continuum, or drag it where it's out of the way.")
                }
                let candidates = library.entries.filter { entry in !apps.contains { $0.id == entry.id } }
                if !candidates.isEmpty {
                    Section("From the Library") {
                        ForEach(candidates) { entry in
                            Button(preparing == entry.id ? "Preparing \(entry.record.name)…" : "Prepare \(entry.record.name)") {
                                preparing = entry.id
                                Task {
                                    do { try await Self.prepare(entry, library: library) } catch { problem = (error as? EngineError)?.message ?? "It couldn't be prepared." }
                                    preparing = nil
                                    apps = HostEntry.hosted.apps()
                                }
                            }
                            .disabled(preparing != nil)
                        }
                    }
                }
            }
            .navigationTitle("Hosted")
            .overlay { if apps.isEmpty && library.entries.isEmpty { ContentUnavailableView("Nothing hosted", systemImage: "shippingbox", description: Text("Import an app in the Library first.")) } }
            .onAppear { apps = HostEntry.hosted.apps() }
            .alert("Run \(starting?.name ?? "")?", isPresented: Binding(get: { starting != nil }, set: { if !$0 { starting = nil } })) {
                Button("Close and Run") {
                    if let app = starting { try? HostEntry.hosted.requestLaunch(app); exit(0) }
                }
                Button("Cancel", role: .cancel) { starting = nil }
            } message: {
                let closing = HostEntry.running.map { "\($0.name) and Continuum close; \($0.name)'s data is kept." } ?? "Continuum closes."
                Text("\(closing) Tap Continuum's icon and \(starting?.name ?? "the app") starts inside it. To see Continuum while it runs, tap the Continuum button at the edge of the screen (it shrinks to a thin line after a few seconds; tap it once to bring it back), then Continuum.")
            }
            .alert("Couldn't run", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil; HostEntry.settings.removeObject(forKey: "hostedFailure") } })) {
                Button("OK") { problem = nil; UserDefaults.standard.removeObject(forKey: "hostedFailure") }
            } message: { Text(problem ?? "") }
        }
    }
}

// MARK: Library (Gemini's LibraryEngine and LibraryUI, with the shared ContainerEngine as its package reader)

@MainActor
enum AccountHost {
    static func make() -> AccountViewModel {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Account")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let ledger = AccountLedgerStore(fileURL: root.appendingPathComponent("ledger.json"))
        let guardStore = SignInAttemptGuard(fileURL: root.appendingPathComponent("signin-guard.json"))
        let engine = AccountEngine(
            portalClient: MockAccountPortalClient(),
            ledger: ledger,
            attemptGuard: guardStore
        )
        return AccountViewModel(engine: engine)
    }
}

@MainActor
enum LibraryHost {
    static func make() -> LibraryViewModel {
        let root = HostEntry.root.appendingPathComponent("Catalog")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = AppCatalogStore(fileURL: root.appendingPathComponent("catalog.json"))
        let importer = LibraryImporter(container: ContainerEngine(), catalog: store, packagesDirectory: root.appendingPathComponent("packages"))
        let viewModel = LibraryViewModel(
            store: store,
            importer: importer,
            downloadManager: LibraryDownloadManager(
                transport: HTTPSLibraryDownloadTransport(),
                stagingDirectory: root.appendingPathComponent("downloads"),
                importer: importer
            ),
            repositoryStore: RepositoryStore(fileURL: root.appendingPathComponent("repositories.json"))
        )
        let planner = SignedUpdatePlanner(importer: importer, signer: SigningEngine())
        viewModel.onRequestInstall = { [weak viewModel] entry in
            guard let viewModel, let stagedURL = viewModel.stagedURL(for: entry) else {
                viewModel?.problemMessage = "Staged package for \(entry.record.name) could not be located."
                return
            }
            Task { @MainActor in
                do {
                    let package = SignedUpdatePackage(
                        channel: "local",
                        sequence: 1,
                        expectedBundleIdentifier: entry.record.bundleIdentifier,
                        expectedDigest: entry.record.source,
                        stagedArtifactURL: stagedURL
                    )
                    let handoff = try await planner.prepareInstallPlan(
                        for: package,
                        device: DeviceRecord.ID("local-device"),
                        team: entry.record.installations.first?.team ?? "PENDING_TEAM"
                    )
                    viewModel.problemMessage = "Install plan ready for \(entry.record.name) (\(handoff.plan.parts.count) part(s), status: \(handoff.receipt.outcome?.rawValue ?? "notDispatched")). Connect a paired device and signing identity to dispatch."
                } catch {
                    viewModel.problemMessage = "Could not prepare install plan: \(error.localizedDescription)"
                }
            }
        }
        return viewModel
    }
}

// MARK: Engines

struct EnginesView: View {
    let capabilities = ContainerEngine.capabilities
        + SigningEngine.capabilities
        + LibraryImporter.capabilities
        + AccountEngine.capabilities
        + RenewalEngine.capabilities
        + ConnectEngine.capabilities
        + DataContinuityAdapter.capabilities
    @State private var reports: [CrashLog.Report] = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(capabilities, id: \.name) { capability in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("\(capability.engine.rawValue.capitalized): \(capability.name)")
                                Spacer()
                                Text(label(capability.status)).font(.caption.weight(.semibold)).foregroundStyle(color(capability.status))
                            }
                            Text(capability.note).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("Only what has actually been shown to work is marked as working. Connect and Renewal join when their engines are merged.")
                }
                Section {
                    if reports.isEmpty { Text("No problems recorded.").foregroundStyle(.secondary) }
                    ForEach(reports) { report in
                        NavigationLink {
                            ScrollView { Text(report.text).font(.caption.monospaced()).textSelection(.enabled).padding() }
                                .navigationTitle(report.code)
                                .toolbar { Button("Copy") { UIPasteboard.general.string = report.text } }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(report.code).font(.subheadline.weight(.semibold))
                                Text("\(report.running) · \(report.date.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { offsets in
                        for report in offsets.map({ reports[$0] }) { CrashLog.remove(report, in: HostEntry.problems) }
                        reports = CrashLog.reports(in: HostEntry.problems)
                    }
                } header: { Text("Problem reports") } footer: {
                    Text("When Continuum or a hosted app ends unexpectedly or can't start, what happened is kept here. Nothing is sent anywhere; copy a report to pass it on.")
                }
            }
            .navigationTitle("Engines")
            .onAppear { reports = CrashLog.reports(in: HostEntry.problems) }
        }
    }

    func label(_ status: EngineCapability.Status) -> String {
        switch status {
        case .unavailable: return "Not yet"
        case .simulated: return "Simulated"
        case .macOnly: return "Mac only"
        case .deviceTested: return "On iPhone"
        }
    }

    func color(_ status: EngineCapability.Status) -> Color {
        switch status {
        case .unavailable: return .secondary
        case .simulated, .macOnly: return .orange
        case .deviceTested: return .green
        }
    }
}

#if targetEnvironment(simulator)
/// The on-device signing check: the same IdentityStore and signer path an update uses, with a throwaway identity.
/// Inputs in the folder: identity.p12, code.txt (its one-time code), App/ (an unsigned app bundle).
/// Output: the signed copy and result.json in this app's Documents/identity-test.
enum IdentitySelfTest {
    static func run(_ folder: URL) {
        let out = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("identity-test")
        var steps: [String: String] = [:]
        func step(_ name: String, _ body: () throws -> String) {
            do { steps[name] = "ok: " + (try body()) } catch { steps[name] = "failed: \((error as? EngineError)?.message ?? "\(error)")" }
        }
        try? FileManager.default.removeItem(at: out)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var stored: StoredIdentity?
        step("1 before") { "\(try IdentityStore.identities().count) stored" }
        step("2 wrong code") {
            do { try IdentityStore.importPKCS12(Data(contentsOf: folder.appendingPathComponent("identity.p12")), password: "wrong") }
            catch { return "refused: \((error as? EngineError)?.message ?? "")" }
            throw EngineError(.signing, .identity, "a wrong code was accepted")
        }
        step("3 import") {
            let code = try String(contentsOf: folder.appendingPathComponent("code.txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            stored = try IdentityStore.importPKCS12(Data(contentsOf: folder.appendingPathComponent("identity.p12")), password: code)
            return "\(stored!.commonName) team \(stored!.team) sha1 \(stored!.sha1.prefix(8))"
        }
        step("4 import again") { try IdentityStore.importPKCS12(Data(contentsOf: folder.appendingPathComponent("identity.p12")),
            password: String(contentsOf: folder.appendingPathComponent("code.txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)).sha1 == stored?.sha1
            ? "same identity, \(try IdentityStore.identities().count) stored" : "different" }
        step("5 accessibility") {
            var query: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrLabel: "Continuum signing identity", kSecReturnAttributes: true,
                                          kSecMatchLimit: kSecMatchLimitAll]
            var found: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &found)
            query = [:]
            let values = ((found as? [[CFString: Any]]) ?? []).map { ($0[kSecAttrAccessible] as? String) ?? "?" }
            guard status == errSecSuccess, !values.isEmpty, values.allSatisfy({ $0 == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String }) else {
                throw EngineError(.signing, .identity, "key accessibility \(values) (\(status))")
            }
            return "key is when-unlocked, this device only"
        }
        step("6 sign") {
            guard let stored else { throw EngineError(.signing, .identity, "nothing stored") }
            let app = out.appendingPathComponent("Signed.app")
            try FileManager.default.copyItem(at: folder.appendingPathComponent("App"), to: app)
            let key = try IdentityStore.signingKey(sha1: stored.sha1)
            let hashes = try BundleSigner.sign(bundle: app, entitlements: [:], key: key)
            return "\(hashes.count) bundle(s) signed"
        }
        step("7 remove") {
            guard let stored else { throw EngineError(.signing, .identity, "nothing stored") }
            try IdentityStore.remove(sha1: stored.sha1)
            let left = try IdentityStore.identities().count
            var keyQuery: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrLabel: "Continuum signing identity"]
            keyQuery[kSecMatchLimit] = kSecMatchLimitAll
            let keys = SecItemCopyMatching(keyQuery as CFDictionary, nil)
            return "\(left) stored, key lookup \(keys == errSecItemNotFound ? "finds none" : "status \(keys)")"
        }
        // Which key protections iOS accepts: the key stored on its own (not as an identity), with each variant.
        if let file = try? Data(contentsOf: folder.appendingPathComponent("identity.p12")),
           let code = try? String(contentsOf: folder.appendingPathComponent("code.txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) {
            var items: CFArray?
            _ = SecPKCS12Import(file as CFData, [kSecImportExportPassphrase: code] as CFDictionary, &items)
            if let entry = (items as? [[CFString: Any]])?.first, let value = entry[kSecImportItemIdentity] {
                var key: SecKey?
                _ = SecIdentityCopyPrivateKey(value as! SecIdentity, &key)
                let variants: [(String, SecAccessControlCreateFlags?, Bool)] = [
                    ("A this-device-only", nil, true), ("B + not extractable", nil, false),
                    ("C + user presence", .userPresence, true), ("D + user presence, not extractable", .userPresence, false),
                    ("E + device passcode", .devicePasscode, true)]
                for (name, flags, extractable) in variants {
                    let label = "Continuum probe \(name.prefix(1))"
                    var add: [CFString: Any] = [kSecClass: kSecClassKey, kSecValueRef: key as Any, kSecAttrLabel: label]
                    if let flags {
                        var error: Unmanaged<CFError>?
                        guard let control = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &error) else {
                            steps["8 " + name] = "access control refused"; continue
                        }
                        add[kSecAttrAccessControl] = control
                    } else {
                        add[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                    }
                    if !extractable { add[kSecAttrIsExtractable] = false }
                    let added = SecItemAdd(add as CFDictionary, nil)
                    var read: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrLabel: label, kSecReturnAttributes: true]
                    let context = LAContext(); context.interactionNotAllowed = true
                    read[kSecUseAuthenticationContext] = context
                    var found: CFTypeRef?
                    let listed = SecItemCopyMatching(read as CFDictionary, &found)
                    let attributes = found as? [CFString: Any]
                    var sign: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrLabel: label, kSecReturnRef: true,
                                                 kSecUseAuthenticationContext: context]
                    var ref: CFTypeRef?
                    let fetched = SecItemCopyMatching(sign as CFDictionary, &ref)
                    var signed = "no key"
                    if fetched == errSecSuccess, let ref {
                        var error: Unmanaged<CFError>?
                        signed = SecKeyCreateSignature(ref as! SecKey, .rsaSignatureMessagePKCS1v15SHA256, Data("probe".utf8) as CFData, &error) != nil
                            ? "signed" : "signing refused (\((error?.takeRetainedValue()).map { CFErrorGetCode($0) } ?? 0))"
                    } else { signed = "key fetch \(fetched)" }
                    let exportable = attributes?[kSecAttrIsExtractable].map { "\($0)" } ?? "?"
                    steps["8 " + name] = "add \(added), list \(listed), extractable \(exportable), without prompt: \(signed)"
                    sign = [:]
                    SecItemDelete([kSecClass: kSecClassKey, kSecAttrLabel: label] as CFDictionary)
                }
            }
        }
        let data = try? JSONSerialization.data(withJSONObject: steps, options: [.prettyPrinted, .sortedKeys])
        try? data?.write(to: out.appendingPathComponent("result.json"))
    }
}
#endif
