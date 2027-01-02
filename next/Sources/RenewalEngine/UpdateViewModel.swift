// Continuum Next — RenewalEngine: Reusable update view-model & SwiftUI prompt
// for Sentinel's Update button (iOS) and ContinuumNextMac (macOS).
//
// Displays authenticated release notes, streams download progress, and hands
// the verified candidate to the host via `onCandidateReady` (never auto-dispatches).

import ContinuumCore
import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif

@MainActor
public final class UpdateViewModel: ObservableObject {
    public enum State: Equatable {
        case idle
        case checking
        case upToDate(installedSequence: Int)
        case available(VerifiedRelease)
        case downloading(fraction: Double?)
        case readyToInstall(VerifiedUpdateCandidate)
        case failed(String)
    }

    @Published public private(set) var state: State = .idle
    @Published public private(set) var feed: ReleaseFeedConfig?
    @Published public private(set) var verifiedCandidate: VerifiedUpdateCandidate?

    private let coordinator: UpdateCoordinator
    public var onCandidateReady: ((VerifiedUpdateCandidate) -> Void)?

    public init(
        coordinator: UpdateCoordinator,
        onCandidateReady: ((VerifiedUpdateCandidate) -> Void)? = nil
    ) {
        self.coordinator = coordinator
        self.onCandidateReady = onCandidateReady
    }

    public func checkForUpdates(
        pointerRef: ReleaseResourceRef,
        appIdentifier: String,
        channel: String,
        installedSequence: Int,
        os: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        now: Date = Date()
    ) async {
        await checkUsingDiscovery(installedSequence: installedSequence, os: os, now: now) {
            try await self.coordinator.discoverFeed(
                pointerRef: pointerRef,
                expectedAppIdentifier: appIdentifier,
                expectedChannel: channel
            )
        }
    }

    public func checkGitHubRelease(
        owner: String,
        repository: String,
        appIdentifier: String,
        channel: String,
        installedSequence: Int,
        pointerAssetName: String = "channel-feed.json",
        keyListAssetName: String = "keys.json",
        manifestAssetName: String = "manifest.json",
        artifactAssetName: String? = nil,
        os: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        now: Date = Date()
    ) async {
        await checkUsingDiscovery(installedSequence: installedSequence, os: os, now: now) {
            try await self.coordinator.discoverGitHubRelease(
                owner: owner,
                repository: repository,
                appIdentifier: appIdentifier,
                channel: channel,
                pointerAssetName: pointerAssetName,
                keyListAssetName: keyListAssetName,
                manifestAssetName: manifestAssetName,
                artifactAssetName: artifactAssetName
            )
        }
    }

    private func checkUsingDiscovery(
        installedSequence: Int,
        os: OperatingSystemVersion,
        now: Date,
        discover: () async throws -> ReleaseFeedConfig
    ) async {
        switch state {
        case .checking, .downloading: return
        default: break
        }
        state = .checking
        feed = nil
        verifiedCandidate = nil
        do {
            let discovered = try await discover()
            feed = discovered
            let outcome = try await coordinator.checkForUpdate(
                feed: discovered,
                installedSequence: installedSequence,
                os: os,
                now: now
            )
            switch outcome.status {
            case .upToDate(let seq):
                state = .upToDate(installedSequence: seq)
            case .updateAvailable(let release):
                state = .available(release)
            }
        } catch {
            state = .failed(Self.describe(error))
        }
    }

    public func downloadAndVerify(
        stagingDirectory: URL,
        os: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        now: Date = Date()
    ) async {
        switch state {
        case .checking, .downloading: return
        default: break
        }
        guard let feed else {
            state = .failed("Check for updates before downloading.")
            return
        }
        let release: VerifiedRelease
        switch state {
        case .available(let rel):
            release = rel
        default:
            state = .failed("No verified update is currently selected.")
            return
        }

        state = .downloading(fraction: 0)
        do {
            let candidate = try await coordinator.downloadAndVerify(
                feed: feed,
                release: release,
                stagingDirectory: stagingDirectory,
                os: os,
                now: now,
                onProgress: { [weak self] done, total in
                    let fraction: Double? = total.flatMap { $0 > 0 ? min(max(Double(done) / Double($0), 0), 1) : nil }
                    Task { @MainActor [weak self] in
                        if case .downloading = self?.state {
                            self?.state = .downloading(fraction: fraction)
                        }
                    }
                }
            )
            verifiedCandidate = candidate
            state = .readyToInstall(candidate)
            onCandidateReady?(candidate)
        } catch {
            state = .failed(Self.describe(error))
        }
    }

    /// Reset presentation only. A candidate may already have been handed to
    /// another engine; retain its bytes until ownership-aware cleanup exists.
    public func reset() {
        switch state {
        case .checking, .downloading: return
        default: break
        }
        state = .idle
        feed = nil
        verifiedCandidate = nil
    }

    private static func describe(_ error: Error) -> String {
        if let releaseError = error as? UpdateReleaseError {
            switch releaseError {
            case .busy:
                return "An update check or download is already in progress."
            case .malformed, .unsupportedSchema, .invalid:
                return "The update metadata could not be parsed."
            case .tooLarge:
                return "The update metadata or artifact exceeds the supported size limit."
            case .unknownKey, .keyNotValid, .badSignature:
                return "The update signature could not be verified."
            case .expired, .keysExpired:
                return "The update metadata or publisher key has expired."
            case .rollback:
                return "Refused an older update than the currently trusted sequence."
            case .conflictingRelease:
                return "Refused a conflicting release for the same sequence."
            case .wrongChannel, .wrongApp:
                return "The update belongs to a different app or channel."
            case .unsupportedOS:
                return "This update requires a newer OS version."
            case .artifactWrongSize, .artifactWrongHash, .artifactUnreadable, .artifactNotRegularFile, .packageMismatch:
                return "Downloaded package failed integrity verification and was deleted."
            }
        }
        if let transportError = error as? ReleaseTransportError {
            switch transportError {
            case .ioFailure, .fileAlreadyExists:
                return "Could not stage the verified update package."
            case .invalidResource, .disallowedHost, .insecureScheme, .httpStatus, .responseTooLarge, .sizeMismatch:
                return "Update download failed."
            }
        }
        return "Update check could not be completed."
    }
}

#if canImport(SwiftUI)
public struct UpdatePromptView: View {
    @ObservedObject private var viewModel: UpdateViewModel
    private let title: String
    private let onCheck: () -> Void
    private let onDownload: () -> Void
    private let onInstall: ((VerifiedUpdateCandidate) -> Void)?

    public init(
        title: String = "Software Update",
        viewModel: UpdateViewModel,
        onCheck: @escaping () -> Void,
        onDownload: @escaping () -> Void,
        onInstall: ((VerifiedUpdateCandidate) -> Void)? = nil
    ) {
        self.title = title
        self.viewModel = viewModel
        self.onCheck = onCheck
        self.onDownload = onDownload
        self.onInstall = onInstall
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)

            switch viewModel.state {
            case .idle:
                Text("Check the signed release channel for updates.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Check for Update", action: onCheck)
                    .buttonStyle(.borderedProminent)

            case .checking:
                ProgressView("Checking signed release channel…")

            case .upToDate(let sequence):
                Label("Up to date (sequence \(sequence))", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Button("Check Again", action: onCheck)

            case .available(let release):
                VStack(alignment: .leading, spacing: 8) {
                    Text("Version \(release.manifest.version) (sequence \(release.manifest.sequence))")
                        .font(.subheadline.weight(.semibold))
                    if !release.manifest.notes.isEmpty {
                        ForEach(release.manifest.notes, id: \.self) { note in
                            Text("• \(note)")
                                .font(.callout)
                        }
                    }
                    Text("Size: \(ByteCountFormatter.string(fromByteCount: Int64(release.manifest.artifact.size), countStyle: .file))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Download & Verify", action: onDownload)
                        .buttonStyle(.borderedProminent)
                }

            case .downloading(let fraction):
                if let fraction {
                    ProgressView(value: fraction) {
                        Text("Downloading & verifying…")
                    }
                } else {
                    ProgressView("Downloading & verifying…")
                }

            case .readyToInstall(let candidate):
                Label("Verified \(candidate.release.manifest.version) ready", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                Text("SHA-256: \(String(candidate.artifact.sha256.prefix(16)))…")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                if let onInstall {
                    Button("Install Update") {
                        onInstall(candidate)
                    }
                    .buttonStyle(.borderedProminent)
                }

            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Button("Try Again", action: onCheck)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
