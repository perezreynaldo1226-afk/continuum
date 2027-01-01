// Continuum Next — LibraryEngine Slice 3: Verified update handoff to Signing & InstallPlan.
//
// Bridges verified release candidates (from `RenewalEngine.VerifiedUpdateCandidate`) into
// `LibraryImporter` -> `SigningEngineAPI.plan(...)` -> `InstallPlan` + `InstallReceipt`.
// Stops at `InstallReceipt.Outcome.notDispatched` until signing certificates and Connect
// dispatch are authorized.

import ContinuumCore
import Foundation

public enum UpdateHandoffError: Error, Equatable, Sendable {
    case bundleIdentifierMismatch(expected: String, actual: String)
    case digestMismatch(expected: PackageDigest, actual: PackageDigest)
}

/// Minimal verified release payload passed from `RenewalEngine` (or a host coordinator)
/// into `LibraryEngine` without coupling `LibraryEngine` to `RenewalEngine`.
public struct SignedUpdatePackage: Equatable, Sendable {
    public let channel: String
    public let sequence: Int
    public let expectedBundleIdentifier: String
    public let expectedDigest: PackageDigest
    public let stagedArtifactURL: URL
    public let authenticatedNotes: [String]

    public init(
        channel: String,
        sequence: Int,
        expectedBundleIdentifier: String,
        expectedDigest: PackageDigest,
        stagedArtifactURL: URL,
        authenticatedNotes: [String] = []
    ) {
        self.channel = channel
        self.sequence = sequence
        self.expectedBundleIdentifier = expectedBundleIdentifier
        self.expectedDigest = expectedDigest
        self.stagedArtifactURL = stagedArtifactURL
        self.authenticatedNotes = authenticatedNotes
    }
}

public struct PreparedInstallHandoff: Equatable, Sendable {
    public let entry: CatalogEntry
    public let report: PackageReport
    public let plan: InstallPlan
    public let receipt: InstallReceipt
    public let authenticatedNotes: [String]

    public init(
        entry: CatalogEntry,
        report: PackageReport,
        plan: InstallPlan,
        receipt: InstallReceipt,
        authenticatedNotes: [String]
    ) {
        self.entry = entry
        self.report = report
        self.plan = plan
        self.receipt = receipt
        self.authenticatedNotes = authenticatedNotes
    }
}

/// Prepares an `InstallPlan` and `.notDispatched` `InstallReceipt` for a verified
/// signed update candidate without invoking live signing or Connect dispatch.
public struct SignedUpdatePlanner: Sendable {
    private let importer: LibraryImporter
    private let signer: any SigningEngineAPI

    public init(importer: LibraryImporter, signer: any SigningEngineAPI) {
        self.importer = importer
        self.signer = signer
    }

    public func prepareInstallPlan(
        for candidate: SignedUpdatePackage,
        device: DeviceRecord.ID,
        team: String,
        identity: SigningIdentityRef? = nil,
        preferredMode: ExecutionMode? = nil,
        transport: DeviceRecord.Transport? = nil,
        at now: Date = Date()
    ) async throws -> PreparedInstallHandoff {
        let expectedDigest = candidate.expectedDigest
        let expectedBundleID = candidate.expectedBundleIdentifier
        let (entry, report) = try await importer.importPackage(
            at: candidate.stagedArtifactURL,
            origin: .signedUpdate(channel: candidate.channel, sequence: candidate.sequence),
            preferredMode: preferredMode,
            at: now,
            validateReport: { report in
                guard report.digest == expectedDigest else {
                    throw UpdateHandoffError.digestMismatch(expected: expectedDigest, actual: report.digest)
                }
                guard report.app.identifier.lowercased() == expectedBundleID.lowercased() else {
                    throw UpdateHandoffError.bundleIdentifierMismatch(
                        expected: expectedBundleID,
                        actual: report.app.identifier
                    )
                }
            }
        )

        // Preserve any existing per-part renamed identifier on this device so app data stays intact.
        var existingIdentifiers: [String: String] = [:]
        let priorInstall = entry.record.installations.first { $0.device == device }
        if let priorInstall {
            existingIdentifiers[report.app.identifier] = priorInstall.installedIdentifier
        }

        let plannedParts = try signer.plan(report, team: team, existing: existingIdentifiers)
        let plan = InstallPlan(
            app: entry.id,
            source: report.digest,
            device: device,
            mode: entry.record.mode,
            identity: identity,
            parts: plannedParts,
            replacesExisting: priorInstall != nil,
            transport: transport,
            signedPackage: nil
        )
        let receipt = InstallReceipt(
            plan: plan.id,
            completedAt: now,
            sent: report.digest,
            readBack: [],
            outcome: .notDispatched,
            profileExpiry: nil
        )
        return PreparedInstallHandoff(
            entry: entry,
            report: report,
            plan: plan,
            receipt: receipt,
            authenticatedNotes: candidate.authenticatedNotes
        )
    }
}
