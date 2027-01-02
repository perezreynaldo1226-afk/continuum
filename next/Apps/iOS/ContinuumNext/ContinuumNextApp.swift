// Continuum Next for iPhone: the first host. The Library (import from Files, repositories, updates) is Gemini's
// LibraryUI over the shared engines; Hosted runs apps inside Continuum, each with its own data; Engines lists what
// each engine can do. Nothing here signs, installs or uses an account yet.

import AccountEngine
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
import WebKit
import UserNotifications
import UniformTypeIdentifiers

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

    /// Web logins and site data, one set per hosted app and one for Continuum (see HostedWebData).
    static let web = HostedWebData(library: FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0],
                                   stash: root.appendingPathComponent("WebData", isDirectory: true))

    static func main() {
        var app = hosted.takeLaunch()
        _ = settings
        // First, before anything can open them: the web data of whoever runs now.
        do { try web.use(app?.id.uuidString ?? HostedWebData.continuum) } catch {
            if let refused = app {
                settings.set("\(refused.name)'s web data couldn't be put in place, so it wasn't started.", forKey: "hostedFailure")
                app = nil
            }
            try? web.use(HostedWebData.continuum)
        }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let running = app.map { "\($0.name) (\($0.bundleIdentifier)), hosted in Continuum \(version)" } ?? "Continuum \(version)"
        CrashLog.start(in: problems, running: running)
        // Removing an app also cancels its reminders.
        HostedStore.onRemove = { id in
            HostedNotifications.removeAll(of: id)
            try? web.forget(id.uuidString)
            Task { @MainActor in try? await WKWebsiteDataStore.remove(forIdentifier: id) }
        }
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
        // Simulator only, to check backups: CONTINUUM_BACKUP_SETUP=<folder> makes that the backup folder, with a test
        // password; CONTINUUM_RESTORE_TEST=<file> restores the first hosted app from that backup, notes the result in
        // Documents/restore.txt, and quits.
        if let folder = ProcessInfo.processInfo.environment["CONTINUUM_BACKUP_SETUP"] {
            MainActor.assumeIsolated {
                try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                try? Backups.shared.chooseFolder(URL(fileURLWithPath: folder))
                try? Backups.shared.setPassword("simulator test password")
            }
        }
        if let file = ProcessInfo.processInfo.environment["CONTINUUM_RESTORE_TEST"] {
            let result = MainActor.assumeIsolated { () -> String in
                guard let target = hosted.apps().first else { return "no app" }
                // CONTINUUM_RESTORE_PASSWORD: typed, as after a new install; otherwise the saved one.
                let typed = ProcessInfo.processInfo.environment["CONTINUUM_RESTORE_PASSWORD"]
                do { try Backups.shared.restore(target, from: URL(fileURLWithPath: file), password: typed); return "restored" }
                catch { return "refused: \(error.localizedDescription)" }
            }
            try? result.write(to: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("restore.txt"), atomically: true, encoding: .utf8)
            exit(0)
        }
        // Simulator only, to check reminders: CONTINUUM_REMINDER_SEED=1 schedules one of Continuum's own (a hosted
        // app mustn't see or cancel it); CONTINUUM_REMINDER_REPORT=1 writes every scheduled reminder and its owner
        // to Documents/reminders.txt, then quits.
        if ProcessInfo.processInfo.environment["CONTINUUM_REMINDER_SEED"] == "1" {
            // Quiet ("provisional") permission needs no prompt, so the check runs without a tap.
            let done = DispatchSemaphore(value: 0)
            UNUserNotificationCenter.current().requestAuthorization(options: [.provisional, .alert]) { granted, error in
                let content = UNMutableNotificationContent(); content.title = "Continuum"
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "continuum.own", content: content,
                                                                             trigger: UNTimeIntervalNotificationTrigger(timeInterval: 3600, repeats: false))) { error in
                    NSLog("CONTINUUM-REMINDER-SEED granted %d, scheduled: %@", granted ? 1 : 0, error.map { "\($0)" } ?? "yes")
                    done.signal()
                }
            }
            done.wait()
        }
        if ProcessInfo.processInfo.environment["CONTINUUM_REMINDER_REPORT"] == "1" {
            let done = DispatchSemaphore(value: 0)
            UNUserNotificationCenter.current().getPendingNotificationRequests { requests in
                let lines = requests.map { "\($0.identifier) \(HostedNotifications.owner($0.content.userInfo).map { $0 == hosted.apps().first?.id ? "hosted" : "other" } ?? "continuum")" }.sorted()
                try? lines.joined(separator: ", ").write(to: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("reminders.txt"), atomically: true, encoding: .utf8)
                done.signal()
            }
            done.wait()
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
        DispatchQueue.global(qos: .utility).async { HostedNotifications.removeLeftovers(keeping: Set(hosted.apps().map(\.id))) }
        // An identity stored by an older Continuum gets the protection that lets renewal sign while locked.
        if app == nil { DispatchQueue.global(qos: .utility).async { _ = try? IdentityStore.upgradeProtection() } }
        // Taps on reminders while Continuum shows its own screens (a hosted app's go through its relay instead).
        UNUserNotificationCenter.current().delegate = ReminderRoute.shared
        ContinuumNextApp.main()
    }
}

/// A tapped reminder of a hosted app, while Continuum shows its own screens: the Hosted tab offers to run that app
/// (iOS can't start it in the same launch).
final class ReminderRoute: NSObject, ObservableObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = ReminderRoute()
    @MainActor @Published var app: HostedApp?

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
        completion([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completion: @escaping () -> Void) {
        let owner = HostedNotifications.owner(response.notification.request.content.userInfo)
        completion()
        guard let owner else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.app = HostEntry.hosted.apps().first { $0.id == owner } } }
    }
}

extension ContinuumNextApp {
    /// iOS put the shared file in Continuum's own Inbox; once handled (or turned down), it goes.
    func discardIncoming() {
        if let file = incoming, file.path.contains("/Inbox/") { try? FileManager.default.removeItem(at: file) }
        incoming = nil
    }
}

struct ContinuumNextApp: App {
    @StateObject private var library = LibraryHost.make()
    @State private var tab = "library"
    @State private var crash: CrashLog.Report?
    @StateObject private var reminders = ReminderRoute.shared
    /// A file shared to Continuum ("Open in Continuum") while it shows its own screens.
    @State private var incoming: URL?
    @State private var received: (file: String, app: HostedApp)?

    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                LibraryRootView(viewModel: library).tabItem { Label("Library", systemImage: "square.stack") }.tag("library")
                HostedView(library: library).tabItem { Label("Hosted", systemImage: "shippingbox") }.tag("hosted")
                AccountView().tabItem { Label("Account", systemImage: "person.crop.circle") }.tag("account")
                EnginesView().tabItem { Label("Engines", systemImage: "gearshape.2") }.tag("engines")
            }
            .alert(crash.map { "Closed unexpectedly: \($0.code)" } ?? "", isPresented: Binding(get: { crash != nil }, set: { if !$0 { crash = nil } })) {
                Button("Copy Report") { UIPasteboard.general.string = crash?.text; crash = nil }
                Button("OK", role: .cancel) { crash = nil }
            } message: {
                Text("While running \(crash?.running ?? ""). The report is kept in Engines › Problem reports; copy it to pass it on.")
            }
            .onAppear { crash = CrashLog.unseen(in: HostEntry.problems).first }
            .onReceive(reminders.$app) { if $0 != nil { tab = "hosted" } }
            .onOpenURL { url in if url.isFileURL { incoming = url } }
            .confirmationDialog("Open \(incoming?.lastPathComponent ?? "")", isPresented: Binding(get: { incoming != nil }, set: { if !$0 { discardIncoming() } }), titleVisibility: .visible) {
                if let file = incoming {
                    if file.pathExtension.lowercased() == "ipa" {
                        Button("Add to Library") { Task { _ = await library.importPackage(from: file); discardIncoming(); tab = "library" } }
                    }
                    ForEach(HostEntry.hosted.apps()) { app in
                        Button("Give to \(app.name)") {
                            do { try HostEntry.hosted.receive(file, for: app); received = (file.lastPathComponent, app) } catch { }
                            discardIncoming()
                        }
                    }
                }
            } message: {
                Text(HostEntry.hosted.apps().isEmpty ? "No apps run in Continuum yet." : "It goes into that app's files (its Inbox folder). While an app runs in Continuum, a file you share to Continuum goes to that app, if it opens files.")
            }
            .alert("Given to \(received?.app.name ?? "")", isPresented: Binding(get: { received != nil }, set: { if !$0 { received = nil } })) {
                Button("Close and Run") { if let app = received?.app { try? HostEntry.hosted.requestLaunch(app); exit(0) } }
                Button("Later", role: .cancel) { received = nil }
            } message: {
                Text("\(received?.file ?? "The file") is in \(received?.app.name ?? "the app")'s files, in its Inbox folder. Run it to use it: Continuum closes, then tap Continuum's icon.")
            }
            // Apps used since their last backup are backed up now, one at a time, while Continuum is open.
            .task { await Backups.shared.automaticBackups() }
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
                // CONTINUUM_OPEN_TEST=<file>: as if that file were shared to Continuum.
                if let path = environment["CONTINUUM_OPEN_TEST"] { incoming = URL(fileURLWithPath: path) }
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
    @StateObject private var backups = Backups.shared
    @State private var removing: HostedApp?
    @State private var choosingFolder = false
    @State private var settingPassword = false
    @State private var restoringApp: HostedApp?
    @State private var restoreFile: URL?
    @State private var restorePassword = ""
    @State private var askPassword = false
    @State private var done: String?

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
                                if backups.working == app.id {
                                    Text("Backing up…").font(.caption).foregroundStyle(.secondary)
                                } else if let last = backups.lastBackup(app) {
                                    Text("Backed up \(last.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if let resume, app.id == HostEntry.running?.id {
                                Button("Resume", action: resume).buttonStyle(.borderedProminent)
                            } else {
                                Button("Run") { starting = app }.buttonStyle(.borderedProminent)
                            }
                        }
                        .contextMenu {
                            Button("Back Up Now", systemImage: "arrow.up.doc") { backUp(app) }.disabled(!backups.ready || app.id == HostEntry.running?.id)
                            Button("Restore from Backup…", systemImage: "arrow.counterclockwise") { restoringApp = app }.disabled(app.id == HostEntry.running?.id)
                            Button("Remove…", systemImage: "trash", role: .destructive) { removing = app }.disabled(app.id == HostEntry.running?.id)
                        }
                        .swipeActions {
                            if app.id != HostEntry.running?.id { Button("Remove", role: .destructive) { removing = app } }
                        }
                    }
                } footer: {
                    Text("Each app runs inside Continuum with its own data, apart from Continuum's and every other app's. Press and hold an app to back it up, restore it or remove it.\n\nWhile an app runs, the Continuum button sits at the screen edge and shrinks to a thin line; tap it to bring it back, tap again for Continuum, or drag it where it's out of the way.")
                }
                Section {
                    if let name = backups.folderName {
                        LabeledContent("Folder", value: name)
                    }
                    Button(backups.folderName == nil ? "Choose Backup Folder…" : "Change Folder…") { choosingFolder = true }
                    Button(backups.hasPassword ? "Change Backup Password…" : "Set Backup Password…") { settingPassword = true }
                    Toggle("Back Up After Use", isOn: $backups.automatic).disabled(!backups.ready)
                } header: { Text("Backups") } footer: {
                    Text("Each app's data is saved as an encrypted file in a folder you choose, such as iCloud Drive or On My iPhone. It's kept even if Continuum is deleted. After you've used an app, it's backed up the next time Continuum opens; the newest \(Backups.keep) of each app are kept. Its settings are included; logins an app keeps in its keychain aren't, so you may need to sign in again after a restore.")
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
            .onReceive(ReminderRoute.shared.$app) { app in
                guard let app else { return }
                ReminderRoute.shared.app = nil
                if app.id != HostEntry.running?.id { starting = app }
            }
            .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
                do { try backups.chooseFolder(result.get()) } catch { problem = error.localizedDescription }
            }
            .fileImporter(isPresented: Binding(get: { restoringApp != nil && restoreFile == nil && !askPassword }, set: { if !$0 && restoreFile == nil { restoringApp = nil } }),
                          allowedContentTypes: [.item]) { result in
                restoreFile = try? result.get()
            }
            .sheet(isPresented: $settingPassword) { BackupPasswordSheet() }
            .confirmationDialog("Replace \(restoringApp?.name ?? "")'s data with this backup?", isPresented: Binding(get: { restoreFile != nil && !askPassword }, set: { if !$0 && !askPassword { restoreFile = nil; restoringApp = nil } }), titleVisibility: .visible) {
                Button("Replace Its Data", role: .destructive) { restore(password: nil) }
                Button("Cancel", role: .cancel) { restoreFile = nil; restoringApp = nil }
            } message: { Text("What it has now is replaced by the backup. Logins kept in its keychain stay as they are.") }
            .alert("Backup password", isPresented: $askPassword) {
                SecureField("Password", text: $restorePassword)
                Button("Restore") { restore(password: restorePassword) }
                Button("Cancel", role: .cancel) { restoreFile = nil; restoringApp = nil; restorePassword = "" }
            } message: { Text("The password this backup was made with.") }
            .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
                if let app = removing {
                    if backups.ready {
                        Button("Back Up, Then Remove") {
                            Task {
                                do { try await backups.backUp(app); try HostEntry.hosted.remove(app) } catch { problem = error.localizedDescription }
                                apps = HostEntry.hosted.apps()
                            }
                        }
                    }
                    Button("Remove, Keep Its Data") { try? HostEntry.hosted.remove(app, keepingData: true); apps = HostEntry.hosted.apps() }
                    Button("Remove With Its Data", role: .destructive) { try? HostEntry.hosted.remove(app); apps = HostEntry.hosted.apps() }
                }
            } message: {
                Text(backups.ready ? "Removing it with its data deletes its data for good, unless it's backed up." : "Removing it with its data deletes its data for good. Set up Backups below to keep a copy.")
            }
            .alert("Done", isPresented: Binding(get: { done != nil }, set: { if !$0 { done = nil } })) { Button("OK") { done = nil } } message: { Text(done ?? "") }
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
                Button("OK") { problem = nil; HostEntry.settings.removeObject(forKey: "hostedFailure") }
            } message: { Text(problem ?? "") }
        }
    }
}

// MARK: Library (Gemini's LibraryEngine and LibraryUI, with the shared ContainerEngine as its package reader)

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
            guard status == errSecSuccess, !values.isEmpty, values.allSatisfy({ $0 == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String }) else {
                throw EngineError(.signing, .identity, "key accessibility \(values) (\(status))")
            }
            return "key is after-first-unlock, this device only"
        }
        step("5b upgrade an older identity") {
            // As an older Continuum stored it: usable only while unlocked. Then the upgrade Continuum runs at launch.
            let match: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrLabel: "Continuum signing identity"]
            let downgraded = SecItemUpdate(match as CFDictionary, [kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly] as CFDictionary)
            let changed = try IdentityStore.upgradeProtection()
            var found: CFTypeRef?
            _ = SecItemCopyMatching([kSecClass: kSecClassKey, kSecAttrLabel: "Continuum signing identity", kSecReturnAttributes: true,
                                     kSecMatchLimit: kSecMatchLimitAll] as CFDictionary, &found)
            let values = ((found as? [[CFString: Any]]) ?? []).map { ($0[kSecAttrAccessible] as? String) ?? "?" }
            guard downgraded == errSecSuccess, changed >= 1, values.allSatisfy({ $0 == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String }),
                  try IdentityStore.upgradeProtection() == 0 else {
                throw EngineError(.signing, .identity, "upgrade: downgrade \(downgraded), changed \(changed), now \(values)")
            }
            return "\(changed) item(s) upgraded; a second run changes none"
        }
        step("6 sign") {
            guard let stored else { throw EngineError(.signing, .identity, "nothing stored") }
            let app = out.appendingPathComponent("Signed.app")
            try FileManager.default.copyItem(at: folder.appendingPathComponent("App"), to: app)
            let key = try IdentityStore.signingKey(sha1: stored.sha1)
            let hashes = try BundleSigner.sign(bundle: app, entitlements: [:], key: key)
            return "\(hashes.count) bundle(s) signed"
        }
        step("6b check the signature") {
            // The check the signer runs after signing, here on iOS: the app's CMS signature over its CodeDirectory.
            guard let stored else { throw EngineError(.signing, .identity, "nothing stored") }
            let app = out.appendingPathComponent("Signed.app")
            let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("Info.plist")), format: nil) as? [String: Any]
            let program = try Data(contentsOf: app.appendingPathComponent(info?["CFBundleExecutable"] as? String ?? ""))
            let signature = try CodeSignature(slice: program)
            let certificate = try IdentityStore.signingKey(sha1: stored.sha1).certificates[0]
            guard let cms = signature.blobs[0x10000] else { throw EngineError(.signing, .identity, "no CMS signature") }
            let directory = signature.directories[0].blob
            guard SigningEngine.signatureVerifies(cms, content: directory, certificate: certificate) else {
                throw EngineError(.signing, .identity, "the signature doesn't verify")
            }
            guard !SigningEngine.signatureVerifies(cms, content: directory + Data([0]), certificate: certificate) else {
                throw EngineError(.signing, .identity, "a changed CodeDirectory verified")
            }
            return "verifies; a changed CodeDirectory doesn't"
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

// MARK: Backups of hosted apps' data

/// Hosted apps' data, backed up as encrypted files into a folder the user chose in Files (iCloud Drive or On My
/// iPhone), outside Continuum, so it outlives Continuum being deleted. The password is set once and kept in
/// Continuum's keychain for automatic backups; it's typed again only to restore somewhere it isn't saved.
@MainActor
final class Backups: ObservableObject {
    static let shared = Backups()
    static let keep = 3
    @Published private(set) var folderName: String?
    @Published private(set) var hasPassword = false
    @Published var automatic: Bool { didSet { HostEntry.settings.set(automatic, forKey: "backupAutomatic") } }
    @Published private(set) var working: UUID?

    private init() {
        automatic = HostEntry.settings.object(forKey: "backupAutomatic") as? Bool ?? true
        hasPassword = Self.savedPassword() != nil
        folderName = (try? withFolder { $0.lastPathComponent })
    }

    var ready: Bool { folderName != nil && hasPassword }

    // MARK: Folder

    func chooseFolder(_ url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        HostEntry.settings.set(try url.bookmarkData(), forKey: "backupFolder")
        folderName = url.lastPathComponent
    }

    func withFolder<T>(_ body: (URL) throws -> T) throws -> T {
        guard let bookmark = HostEntry.settings.data(forKey: "backupFolder") else { throw Failure("Choose a backup folder first.") }
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if stale { HostEntry.settings.set(try? url.bookmarkData(), forKey: "backupFolder") }
        return try body(url)
    }

    // MARK: Password (Continuum's own keychain group)

    static let passwordItem: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "org.continuum.next.backup",
                                                kSecAttrAccount: "password", kSecUseDataProtectionKeychain: true]

    static func savedPassword() -> String? {
        var result: CFTypeRef?
        var query = passwordItem; query[kSecReturnData] = true
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func setPassword(_ password: String) throws {
        guard password.count >= HostedAppBackup.minimumPasswordLength else { throw Failure(HostedAppBackup.Problem.weakPassword.words) }
        SecItemDelete(Self.passwordItem as CFDictionary)
        var item = Self.passwordItem
        item[kSecValueData] = Data(password.utf8)
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Failure("The password couldn't be saved.") }
        hasPassword = true
    }

    // MARK: Backing up and restoring

    static var work: URL { HostEntry.root.appendingPathComponent("BackupWork", isDirectory: true) }
    static var available: Int {
        Int((try? HostEntry.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0)
    }

    static func stampFile(_ app: HostedApp) -> URL { HostEntry.hosted.data(app).deletingLastPathComponent().appendingPathComponent("backed-up.json") }

    func lastBackup(_ app: HostedApp) -> Date? { try? JSONDecoder().decode(Date.self, from: Data(contentsOf: Self.stampFile(app))) }

    /// Whether the app was used since its last backup (or never backed up).
    func needsBackup(_ app: HostedApp) -> Bool {
        guard let opened = HostEntry.hosted.lastOpened(app) else { return false }
        return lastBackup(app).map { opened > $0 } ?? true
    }

    func backUp(_ app: HostedApp) async throws {
        guard app.id != HostEntry.running?.id else { throw Failure("\(app.name) is running; it's backed up once it's closed.") }
        guard let password = Self.savedPassword() else { throw Failure("Set a backup password first.") }
        working = app.id
        defer { working = nil }
        let data = HostEntry.hosted.data(app), identifier = app.bundleIdentifier, name = app.name
        let settings = try Self.exportSettings(app)
        defer { try? FileManager.default.removeItem(at: settings) }
        try withFolder { folder in
            let target = folder.appendingPathComponent(HostedAppBackup.fileName(app: name, at: Date()))
            try HostedAppBackup.create(data: data, settings: settings, identifier: identifier, to: target, password: password,
                                       work: Self.work, available: Self.available)
            Self.prune(folder, app: name)
        }
        try JSONEncoder().encode(Date()).write(to: Self.stampFile(app), options: .atomic)
    }

    /// Keeps the newest `keep` backups of the app in the folder; older ones of it go. Other files are untouched.
    static func prune(_ folder: URL, app: String) {
        let sample = HostedAppBackup.fileName(app: app, at: Date(timeIntervalSince1970: 0))
        let prefix = String(sample.dropLast("1970-01-01 000000.\(HostedAppBackup.fileExtension)".count))
        let mine = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { name in
            guard name.hasPrefix(prefix) else { return false }
            let rest = name.dropFirst(prefix.count)
            return rest.range(of: #"^\d{4}-\d{2}-\d{2} \d{6}\."# + HostedAppBackup.fileExtension + "$", options: .regularExpression) != nil
        }.sorted()
        for old in mine.dropLast(keep) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(old)) }
    }

    func restore(_ app: HostedApp, from file: URL, password typed: String?) throws {
        guard app.id != HostEntry.running?.id else { throw Failure("Close \(app.name) first, then restore it.") }
        guard let password = typed ?? Self.savedPassword() else { throw Failure(HostedAppBackup.Problem.wrongPassword.words) }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        try HostedAppBackup.restore(file, identifier: app.bundleIdentifier, password: password, into: HostEntry.hosted.data(app),
                                    work: Self.work, available: Self.available) { saved in try Self.importSettings(saved, into: app) }
    }

    /// The app's settings (kept by the system in Continuum's Preferences, not its data folder), as files: "app.plist"
    /// for its own, "<group>.plist" for each app group. Named without the app's id, so they fit a new install too.
    static func exportSettings(_ app: HostedApp) throws -> URL {
        let folder = work.appendingPathComponent("settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let domain = HostedStore.settingsDomain(app.id)
        for name in HostEntry.hosted.settingsDomains(app.id) {
            CFPreferencesAppSynchronize(name as CFString)
            guard let values = HostEntry.settings.persistentDomain(forName: name) else { continue }
            let key = name == domain ? "app" : String(name.dropFirst(domain.count + 1))
            let bytes = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
            try bytes.write(to: folder.appendingPathComponent(key + ".plist"), options: .atomic)
        }
        return folder
    }

    /// Replaces the app's settings with the saved ones.
    static func importSettings(_ folder: URL, into app: HostedApp) throws {
        HostEntry.hosted.removeSettings(app.id)
        let domain = HostedStore.settingsDomain(app.id)
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file.pathExtension == "plist" {
            let key = file.deletingPathExtension().lastPathComponent
            guard key == "app" || HostedRuntime.isGroupName(key),
                  let values = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any] else { continue }
            let name = key == "app" ? domain : "\(domain).\(key)"
            HostEntry.settings.setPersistentDomain(values, forName: name)
            CFPreferencesAppSynchronize(name as CFString)
        }
    }

    /// Backs up, one at a time, every app used since its last backup. Only at a normal launch (nothing hosted running).
    func automaticBackups() async {
        guard automatic, ready, HostEntry.running == nil else { return }
        for app in HostEntry.hosted.apps() where needsBackup(app) { try? await backUp(app) }
    }

    struct Failure: Error, LocalizedError { let words: String; init(_ words: String) { self.words = words }; var errorDescription: String? { words } }
}

/// Setting the backup password once.
struct BackupPasswordSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var first = ""
    @State private var second = ""
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Password", text: $first).textContentType(.newPassword)
                    SecureField("Same password again", text: $second).textContentType(.newPassword)
                } footer: {
                    Text("At least \(HostedAppBackup.minimumPasswordLength) characters. Continuum remembers it on this iPhone for automatic backups. You need it to restore a backup on a new install, and it can't be recovered, so keep it somewhere safe. Backups can hold personal data from your apps.")
                }
                if let problem { Text(problem).foregroundStyle(.red) }
            }
            .navigationTitle("Backup Password")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard first == second else { problem = "The two passwords aren't the same."; return }
                        do { try Backups.shared.setPassword(first); dismiss() } catch { problem = error.localizedDescription }
                    }
                    .disabled(first.isEmpty)
                }
            }
        }
    }
}

extension HostedView {
    func backUp(_ app: HostedApp) {
        Task {
            do { try await backups.backUp(app); done = "\(app.name) is backed up." } catch { problem = error.localizedDescription }
            apps = HostEntry.hosted.apps()
        }
    }

    func restore(password: String?) {
        guard let app = restoringApp, let file = restoreFile else { return }
        do {
            try backups.restore(app, from: file, password: password)
            done = "\(app.name)'s data is restored."
            restoreFile = nil; restoringApp = nil; restorePassword = ""; askPassword = false
        } catch HostedAppBackup.Problem.wrongPassword where password == nil {
            askPassword = true
        } catch {
            problem = error.localizedDescription
            restoreFile = nil; restoringApp = nil; restorePassword = ""; askPassword = false
        }
    }
}
