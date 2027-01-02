import AppKit
import Combine
import ContainerEngine
import ConnectEngine
import ContinuumCore
import Foundation
import RenewalEngine
import SigningEngine
import UniformTypeIdentifiers

/// Shared local review state. No signing or installation is dispatched.
@MainActor
final class MacWorkspace: ObservableObject {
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
    @Published var selectedDevice: DeviceRecord.ID?
    @Published var action: Action = .install {
        didSet { plannedParts = []; planError = nil }
    }
    @Published var team = "" {
        didSet { plannedParts = []; planError = nil }
    }
    @Published private(set) var plannedParts: [PlannedPart] = []
    @Published private(set) var planError: String?
    @Published private(set) var jobs: [RenewalJob] = []
    @Published private(set) var activityMessage = "Not loaded"
    @Published private(set) var loadingActivity = false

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
        guard panel.runModal() == .OK, let url = panel.url else { return }
        package = nil
        packageURL = nil
        packageError = nil
        plannedParts = []
        planError = nil
        reading = true
        Task {
            defer { reading = false }
            do {
                package = try await Task.detached(priority: .userInitiated) {
                    try ContainerEngine().inspect(url)
                }.value
                packageURL = url
            } catch {
                packageError = (error as? EngineError)?.message ?? "The selected package could not be inspected."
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

    /// Reads a local journal only. The future installation coordinator writes it.
    func readActivity() {
        guard !loadingActivity else { return }
        loadingActivity = true
        Task {
            defer { loadingActivity = false }
            do {
                guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
                    activityMessage = "Application Support is unavailable."
                    return
                }
                let path = support.appendingPathComponent("ContinuumNext", isDirectory: true).appendingPathComponent("renewal.json")
                let engine = RenewalEngine(file: path, planner: try RenewalPlanner())
                jobs = try await engine.jobs()
                activityMessage = jobs.isEmpty ? "No recorded renewal jobs." : "\(jobs.count) recorded renewal job(s)."
            } catch {
                jobs = []
                activityMessage = "The local renewal journal could not be read."
            }
        }
    }
}
