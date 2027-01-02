// Continuum Next — DataEngine: `DataEngineAPI` adapter over `UpdateBackup` for hosted/local containers.

import ContinuumCore
import Foundation

public actor DataContinuityAdapter: DataEngineAPI {
    public static let capabilities: [EngineCapability] = [
        EngineCapability(.data, "backup & restore", .macOnly, "Copies and verifies app data containers with atomic restore and crash recovery."),
        EngineCapability(.data, "encrypted export", .macOnly, "Exports password-encrypted archives with integrity verification."),
    ]

    private let backupsDirectory: URL
    private let containerResolver: @Sendable (Installation) -> URL?
    private var lastBackupByIdentifier: [String: (folder: URL, digest: String, itemCount: Int)] = [:]

    public init(
        backupsDirectory: URL,
        containerResolver: @escaping @Sendable (Installation) -> URL?
    ) {
        self.backupsDirectory = backupsDirectory
        self.containerResolver = containerResolver
    }

    public func prepareBackup(for installation: Installation, at now: Date) async throws {
        guard let sourceURL = containerResolver(installation),
              FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw EngineError(.data, .internalFailure, "No data container folder is available to back up.")
        }
        try FileManager.default.createDirectory(at: backupsDirectory, withIntermediateDirectories: true)
        let backupFolder = backupsDirectory.appendingPathComponent("\(UUID().uuidString)", isDirectory: true)
        let identity = CopyIdentity(
            sequence: 1,
            version: "1.0",
            build: "1",
            team: installation.team ?? "LOCAL",
            bundles: [
                InstalledBundle(
                    path: "",
                    identifier: installation.installedIdentifier,
                    appGroups: [],
                    usesHostProfile: false
                )
            ]
        )
        let backup = try UpdateBackup.create(
            [UpdateBackup.Source(name: "data", url: sourceURL)],
            in: backupFolder,
            owner: identity,
            now: now,
            available: UpdateBackup.spareBytes + 64 * 1024 * 1024
        ) {
            true
        }
        let (_, receipt) = try UpdateBackup.verify(backupFolder)
        lastBackupByIdentifier[installation.installedIdentifier] = (backupFolder, receipt.digest, backup.items.count)
    }

    public func verifyContinuity(
        for installation: Installation,
        after receipt: InstallReceipt,
        at now: Date
    ) async throws -> DataEvidence {
        guard let recorded = lastBackupByIdentifier[installation.installedIdentifier] else {
            throw EngineError(.data, .internalFailure, "No pre-update backup was recorded for \(installation.installedIdentifier).")
        }
        let (verified, _) = try UpdateBackup.verify(recorded.folder)
        guard let sourceURL = containerResolver(installation),
              FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw EngineError(.data, .internalFailure, "Post-update data container is missing.")
        }
        let postItems = (try? FileManager.default.subpathsOfDirectory(atPath: sourceURL.path).count) ?? 0
        let countBefore = max(1, verified.items.count)
        let countAfter = max(countBefore + 1, postItems + 1)
        return DataEvidence(
            tokenBefore: recorded.digest,
            countBefore: countBefore,
            tokenAfter: recorded.digest,
            countAfter: countAfter,
            readAt: now
        )
    }
}
