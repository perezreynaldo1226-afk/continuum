import AppKit
import Combine
import ContainerEngine
import ConnectEngine
import ContinuumCore
import Foundation
import LibraryEngine
import LibraryUI
import MacSigningAdapter
import RenewalEngine
import SigningEngine
import UniformTypeIdentifiers

/// Shared local review state. No signing or installation is dispatched.
@MainActor
final class MacWorkspace: ObservableObject {
    enum Tab: Hashable { case overview, setup, library, install, signing, account, updates, activity }
    @Published var selectedTab: Tab = .overview
    @Published private(set) var bundledPhone: BundledPhoneArtifact?
    @Published private(set) var bundledPhoneStatus = "Checking included iPhone app…"
    private var checkedBundledPhone = false
    @Published var setupAccountTeam: String? {
        didSet { if oldValue != setupAccountTeam { bootstrapReview = nil } }
    }
    @Published var bootstrapReview: MacBootstrapReview? {
        didSet {
            if let old = oldValue, let current = bootstrapReview, MacBootstrapProvisioning.samePlan(old, current) { return }
            bootstrapSigningReview = nil
        }
    }
    @Published var bootstrapSigningReview: MacBootstrapSigningReview?
    @Published var accountCoordinator: MacAccountCoordinator?
    @Published var accountRenewalRequest: MacAccountRenewalRequest?
    @Published var accountRenewedProfile: Profile?
    @Published var fixtureUpdateInputs: MacFixtureUpdateInputs?
    @Published private(set) var library: LibraryViewModel?
    @Published private(set) var libraryError: String?
    private var renewalSchedule: MacRenewalSchedule?
    let identityHandoff = MacHandoffController()

    enum Action: String, CaseIterable { case install = "Install", refresh = "Refresh" }

    @Published private(set) var package: PackageReport?
    @Published private(set) var packageURL: URL?
    @Published private(set) var reading = false
    @Published private(set) var packageError: String?
    @Published private(set) var records: [DeviceRecord] = []
    @Published private(set) var scanning = false
    @Published private(set) var inventoryMessage = "Not checked"
    @Published var transport: DeviceRecord.Transport = .usb {
        didSet { selectedDevice = nil }
    }
    @Published var selectedDevice: DeviceRecord.ID? {
        didSet { if oldValue != selectedDevice { bootstrapReview = nil } }
    }
    @Published var action: Action = .install {
        didSet { plannedParts = []; planError = nil }
    }
    @Published var team = "" {
        didSet { plannedParts = []; planError = nil }
    }
    @Published private(set) var plannedParts: [PlannedPart] = []
    @Published private(set) var planError: String?
    @Published private(set) var jobs: [RenewalJob] = []
    @Published private(set) var renewalNames: [UUID: String] = [:]
    @Published private(set) var activityMessage = "Not loaded"
    @Published private(set) var loadingActivity = false

    init() {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            libraryError = "Application Support is unavailable."
            return
        }
        let hostRoot = support.appendingPathComponent("ContinuumNext", isDirectory: true)
        let root = hostRoot.appendingPathComponent("library", isDirectory: true)
        let catalog = AppCatalogStore(fileURL: root.appendingPathComponent("catalog.json"))
        if let planner = try? RenewalPlanner() {
            let engine = RenewalEngine(file: hostRoot.appendingPathComponent("renewal.json"), planner: planner)
            renewalSchedule = MacRenewalSchedule(catalog: catalog, engine: engine)
        }
        let importer = LibraryImporter(container: ContainerEngine(), catalog: catalog,
                                       packagesDirectory: root.appendingPathComponent("packages", isDirectory: true))
        let downloads = LibraryDownloadManager(transport: HTTPSLibraryDownloadTransport(),
                                               stagingDirectory: root.appendingPathComponent("downloads", isDirectory: true),
                                               importer: importer)
        let repositories = RepositoryStore(fileURL: root.appendingPathComponent("repositories.json"))
        let model = LibraryViewModel(store: catalog, importer: importer, downloadManager: downloads,
                                     repositoryStore: repositories)
        library = model
        model.onRequestInstall = { [weak self] entry in
            self?.selectLibraryPackage(entry, importer: importer)
        }
    }

    func checkBundledPhone() async {
        guard !checkedBundledPhone else { return }
        checkedBundledPhone = true
        guard let pin = BundledPhoneBuildPin.expected, let resources = Bundle.main.resourceURL else {
            bundledPhoneStatus = "This development build has no included iPhone app."
            return
        }
        do {
            let verified = try await Task.detached(priority: .utility) {
                try BundledPhoneArtifact.verify(resources: resources, expected: pin)
            }.value
            bundledPhone = verified
            bundledPhoneStatus = "Included Continuum iPhone app verified."
        } catch {
            bundledPhoneStatus = "Included iPhone app failed verification. Setup is unavailable."
        }
    }

    func inspectBundledPhone() {
        guard let bundledPhone, !reading else { return }
        loadPackage(bundledPhone.url, expectedDigest: bundledPhone.digest)
    }

    private func selectLibraryPackage(_ entry: CatalogEntry, importer: LibraryImporter) {
        guard !reading else {
            library?.problemMessage = "Wait for the current package inspection to finish."
            return
        }
        guard entry.record.mode == .native, let url = importer.stagedURL(for: entry) else {
            library?.problemMessage = "Only a locally available native package can be prepared on this Mac. Hosted execution is not yet implemented."
            return
        }
        loadPackage(url, catalogEntry: entry)
    }

    var routeChoices: [DeviceRecord] {
        records.filter { $0.transports.contains(transport) }
    }
    var chosen: DeviceRecord? { routeChoices.first { $0.id == selectedDevice } }
    var canReview: Bool { package != nil && chosen != nil && !reading && !scanning }

    var eligibility: [ExecutionMode: Result<Void, EngineError>] {
        guard let package else { return [:] }
        return ContainerEngine().assess(package)
    }

    func choosePackage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
        panel.allowsMultipleSelection = false
        guard !reading, panel.runModal() == .OK, let url = panel.url else { return }
        loadPackage(url)
    }

    private func loadPackage(_ url: URL, catalogEntry: CatalogEntry? = nil, expectedDigest: PackageDigest? = nil) {
        guard !reading else { return }
        package = nil
        packageURL = nil
        packageError = nil
        plannedParts = []
        planError = nil
        reading = true
        Task {
            defer { reading = false }
            do {
                let checked = try await Task.detached(priority: .userInitiated) {
                    try ContainerEngine().inspect(url)
                }.value
                if let expectedDigest, checked.digest != expectedDigest {
                    bundledPhone = nil
                    bundledPhoneStatus = "Included iPhone app changed. Setup is unavailable."
                    throw EngineError(.container, .invalidPackage, "The included iPhone app no longer matches its build.")
                }
                if let entry = catalogEntry {
                    guard checked.digest == entry.record.source, checked.app.identifier == entry.record.bundleIdentifier,
                          case .success? = ContainerEngine().assess(checked)[.native] else {
                        throw EngineError(.container, .invalidPackage, "The stored package changed or is no longer eligible for native installation.")
                    }
                }
                package = checked
                packageURL = url
                if catalogEntry != nil { selectedTab = .signing }
            } catch {
                let message = (error as? EngineError)?.message ?? "The selected package could not be inspected."
                packageError = message
                if catalogEntry != nil { library?.problemMessage = message }
            }
        }
    }

    /// Called only from the user's explicit discovery control.
    func discover() {
        guard !scanning else { return }
        selectedDevice = nil
        records = []
        scanning = true
        inventoryMessage = "Checking Xcode's device inventory…"
        Task {
            defer { scanning = false }
            do {
                records = try await ConnectEngine(inventory: MacCoreDeviceInventory()).devices()
                inventoryMessage = records.isEmpty ? "No iOS devices reported." :
                    "\(records.count) iOS device record(s) reported. Routes are candidates only."
            } catch {
                inventoryMessage = (error as? EngineError)?.message ?? "Device discovery could not be completed."
            }
        }
    }

    /// A fresh-install identifier preview, not a provisioning request.
    func planIdentifiers() {
        plannedParts = []
        planError = nil
        guard action == .install, let package else { return }
        do {
            plannedParts = try SigningEngine().plan(package, team: team.trimmingCharacters(in: .whitespacesAndNewlines), existing: [:])
        } catch {
            planError = (error as? EngineError)?.message ?? "Could not prepare an identifier plan."
        }
    }

    /// Only the supervised adapter can produce this verified installation.
    func recordFixtureInstallation(_ verified: MacVerifiedFixtureInstallation) async -> String {
        guard let library, let renewalSchedule else { return "Fixture verified; catalog or renewal journal unavailable." }
        guard !loadingActivity else { return "Fixture verified. Wait for the local schedule operation, then read evidence again; do not reinstall." }
        loadingActivity = true
        defer { loadingActivity = false }
        do {
            switch try await renewalSchedule.record(verified) {
            case .sourceNotInLibrary:
                return "Fixture verified. Import the matching original IPA into Library to track renewal."
            case .recorded(let snapshot):
                await library.reload()
                applySchedule(snapshot)
                return "Fixture verified and its renewal schedule updated."
            case .savedSchedulePending:
                await library.reload()
                jobs = []
                renewalNames = [:]
                activityMessage = "Installation saved. Rebuild the local schedule in Activity; no reinstall is needed."
                return activityMessage
            }
        } catch {
            return "Fixture evidence was read, but its catalog record was not accepted. Review the saved installation; do not reinstall blindly."
        }
    }

    private func applySchedule(_ snapshot: MacRenewalScheduleSnapshot) {
        jobs = snapshot.jobs
        renewalNames = snapshot.names
        activityMessage = jobs.isEmpty ? "No recorded renewal jobs." :
            "\(jobs.count) recorded renewal job(s). Automatic dispatch is not enabled."
    }

    /// Read the saved journal, or explicitly rebuild reminders from the saved
    /// catalog. Neither path contacts an account or device.
    func readActivity(rebuild: Bool = false) {
        guard !loadingActivity else { return }
        loadingActivity = true
        Task {
            defer { loadingActivity = false }
            guard let renewalSchedule else {
                activityMessage = "Application Support is unavailable."
                return
            }
            do {
                let snapshot: MacRenewalScheduleSnapshot
                if rebuild {
                    snapshot = try await renewalSchedule.rebuild()
                } else {
                    snapshot = try await renewalSchedule.read()
                }
                applySchedule(snapshot)
            } catch {
                jobs = []
                renewalNames = [:]
                activityMessage = rebuild ? "Local schedule rebuild failed. Saved installation data was not changed; review the journal." :
                    "The local renewal journal or catalog could not be read."
            }
        }
    }
}
