#if os(macOS)
import ConnectEngine
import ContainerEngine
import ContinuumCore
import CryptoKit
import Foundation
import Darwin
import SigningEngine

public struct LocalSigningIdentity: Equatable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public init(fingerprint: String, label: String) {
        self.id = fingerprint.lowercased()
        self.label = label
    }
}

/// Local, explicitly requested listing of code-signing identities. No keys are exported,
/// no account is contacted and no signature operation is invoked.
public enum LocalSigningInventory {
    public static func list() throws -> [LocalSigningIdentity] {
        let result = BoundedProcess(executable: URL(fileURLWithPath: "/usr/bin/security"),
                                    arguments: ["find-identity", "-v", "-p", "codesigning"],
                                    timeout: 15, limit: 128 << 10).run()
        guard case let .exited(status, output, _, truncated) = result, status == 0, !truncated else {
            throw EngineError(.signing, .identity, "The local signing identity list could not be read.")
        }
        return try parse(output)
    }

    public static func parse(_ data: Data) throws -> [LocalSigningIdentity] {
        func invalid() -> EngineError { EngineError(.signing, .identity, "The local identity list format is not supported.") }
        guard data.count <= (128 << 10), let text = String(data: data, encoding: .utf8) else { throw invalid() }
        var identities: [LocalSigningIdentity] = []
        var count: Int?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let suffix = " valid identities found"
            if line.hasSuffix(suffix) {
                guard count == nil, let total = Int(line.dropLast(suffix.count)), total >= 0 else { throw invalid() }
                count = total
                continue
            }
            guard count == nil, let close = line.firstIndex(of: ")"),
                  let ordinal = Int(line[..<close]), ordinal == identities.count + 1 else { throw invalid() }
            let rest = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
            let pieces = rest.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard pieces.count == 2, pieces[0].utf8.count == 40,
                  pieces[0].utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                  pieces[1].first == "\"", pieces[1].last == "\"", pieces[1].count > 2 else { throw invalid() }
            identities.append(LocalSigningIdentity(fingerprint: String(pieces[0]), label: String(pieces[1].dropFirst().dropLast())))
        }
        guard count == identities.count, Set(identities.map(\.id)).count == identities.count else { throw invalid() }
        return identities
    }
}

/// Exact, one-fixture signing review. Profile and certificate claims are still
/// provisional; this is NOT an Apple trust verdict or permission to sign/install.
public struct MacSigningReview: Sendable {
    public let source: PackageDigest
    public let identity: LocalSigningIdentity
    public let profileDigest: PackageDigest
    public let profile: Profile
    public let part: PlannedPart
}

public struct UnsignedPreparationResult: Equatable, Sendable {
    public let source: PackageDigest
    public let installedIdentifier: String
    public let removedSignatureFiles: Int
}

public struct MacSignedFixture: Sendable {
    public let device: DeviceRecord.ID
    public let source: PackageDigest
    public let package: URL
    public let digest: PackageDigest
    public let parts: [PlannedPart]
}

public struct MacDeviceTrialReview: Sendable {
    public let device: DeviceRecord
    public let transport: DeviceRecord.Transport
    public let source: PackageDigest
    public let digest: PackageDigest
    public let identifier: String
    public let version: String?
    public let existing: DeviceAppObservation?
    public let reviewedAt: Date
}

public struct MacDeviceTrialResult: Sendable {
    public let toolReportedSuccess: Bool
    public let installedObservation: DeviceAppObservation?
    public let observedRouteAfter: Bool
}

public enum MacSigningWorkflow {
    public static func loadProfile(_ url: URL) throws -> Profile {
        let maxBytes = 4 * 1024 * 1024
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var bytes = Data()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            guard chunk.count <= maxBytes - bytes.count else {
                throw EngineError(.signing, .profile, "The profile exceeds the size limit.")
            }
            bytes.append(chunk)
        }
        guard !bytes.isEmpty else { throw EngineError(.signing, .profile, "The profile is empty.") }
        return try Profile(plist: Profile.decode(bytes), file: bytes)
    }

    public static func review(report: PackageReport, identity: LocalSigningIdentity,
                              profile: Profile, now: Date = Date()) throws -> MacSigningReview {
        guard report.parts.count == 1, let app = report.parts.first, app.identifier == "org.continuum.next.sentinel",
              app.kind == .app, !app.encrypted,
              app.architectures.contains("arm64") else {
            throw EngineError(.signing, .unsupported, "This initial workflow is for the original one-part Sentinel fixture only.")
        }
        guard identity.label.hasPrefix("Apple Development:") || identity.label.hasPrefix("iPhone Developer:"),
              profile.metadata.expiresAt > now, !profile.devices.isEmpty else {
            throw EngineError(.signing, .profile, "Select a development identity and an unexpired device profile.")
        }
        let parts = try SigningEngine().plan(report, team: profile.metadata.team, existing: [:])
        guard parts.count == 1, let part = parts.first,
              profile.metadata.applicationIdentifier == profile.metadata.team + "." + part.installedIdentifier,
              let certificate = profile.certificates.first(where: { Insecure.SHA1.hash(data: $0).map { String(format: "%02x", $0) }.joined() == identity.id }),
              let listedDevice = profile.devices.first,
              profile.mismatches(signing: part.installedIdentifier, certificate: certificate, device: listedDevice, now: now).isEmpty else {
            throw EngineError(.signing, .profile, "The exact App ID and selected certificate must match the profile.")
        }
        let digest = PackageDigest(size: profile.data.count,
                                   sha256: SHA256.hash(data: profile.data).map { String(format: "%02x", $0) }.joined())
        return MacSigningReview(source: report.digest, identity: identity, profileDigest: digest, profile: profile, part: part)
    }

    /// Runs the same preparation used by real signing, discarding all temporary files.
    public static func prepare(source: URL, review: MacSigningReview) throws -> UnsignedPreparationResult {
        try withPrepared(source: source, review: review) { _, report, prepared in
            UnsignedPreparationResult(source: report.digest, installedIdentifier: review.part.installedIdentifier,
                                      removedSignatureFiles: prepared.removed.count)
        }
    }

    /// Explicitly requested local Sentinel signing. Uses only an existing key and profile.
    /// The result is retained in a newly created private directory; no installation or account action.
    public static func sign(source: URL, review: MacSigningReview, outputDirectory: URL,
                            device: DeviceRecord.ID, transport: DeviceRecord.Transport) throws -> MacSignedFixture {
        guard try LocalSigningInventory.list().contains(review.identity) else {
            throw EngineError(.signing, .identity, "The reviewed development identity is no longer available.")
        }
        guard let certificate = review.profile.certificates.first(where: {
            Insecure.SHA1.hash(data: $0).map { String(format: "%02x", $0) }.joined() == review.identity.id
        }) else { throw SentinelTrialJournal.failure() }
        _ = try Profile.identity(certificate: certificate, team: review.profile.metadata.team, keyReference: review.identity.id)
        let profileDevice = try MacCoreDeviceInventory().signingProfileDevice(device: device, transport: transport,
                                                                                profileDevices: review.profile.devices)
        return try withPrepared(source: source, review: review) { root, report, prepared in
            let engine = SigningEngine()
            let profiles = [review.part.installedIdentifier: review.profile]
            let tool = MacBoundedSigningTool()
            let archive = root.appendingPathComponent("signed.ipa")
            let signed = try engine.sign(prepared, report: report, identity: review.identity.id,
                                         profiles: profiles, device: profileDevice, into: archive, tool: tool)
            let checked = try ContainerEngine().inspect(archive)
            guard checked.digest == signed.digest,
                  checked.parts.count == 1,
                  checked.app.identifier == review.part.installedIdentifier,
                  checked.parts.first?.signed == true else {
                throw EngineError(.signing, .invalidPackage, "The packed signed fixture did not match the reviewed result.")
            }
            let app = try ContainerEngine().unpack(archive, report: checked, into: root.appendingPathComponent("readback"))
            try engine.verifySigned(app: app, parts: signed.parts, profiles: profiles, tool: tool)

            // Commit only after the archive itself has passed readback. Never overwrite an existing output.
            let fm = FileManager.default
            let directory = outputDirectory.appendingPathComponent("Sentinel-" + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do {
                let destination = directory.appendingPathComponent("Sentinel.ipa")
                try fm.copyItem(at: archive, to: destination)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                guard try ContainerEngine().inspect(destination).digest == signed.digest else {
                    throw EngineError(.signing, .invalidPackage, "The saved artifact did not match the verified archive.")
                }
                return MacSignedFixture(device: device, source: report.digest, package: destination, digest: signed.digest, parts: signed.parts)
            } catch {
                try? fm.removeItem(at: directory)
                throw error
            }
        }
    }

    private static func withPrepared<T>(source: URL, review: MacSigningReview,
                                        operation: (URL, PackageReport, PreparedBundle) throws -> T) throws -> T {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("continuum-signing-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let copy = root.appendingPathComponent("source.ipa")
        try snapshot(source: source, destination: copy, expected: review.source)
        let report = try ContainerEngine().inspect(copy)
        guard report.digest == review.source else {
            throw EngineError(.signing, .invalidPackage, "The source changed after review.")
        }
        let current = try self.review(report: report, identity: review.identity, profile: review.profile)
        guard current.part == review.part, current.profileDigest == review.profileDigest else {
            throw EngineError(.signing, .identity, "The reviewed signing inputs no longer match.")
        }
        let app = try ContainerEngine().unpack(copy, report: report, into: root.appendingPathComponent("unpacked"))
        let prepared = try SigningEngine().prepare(app: app, report: report, plan: [review.part])
        try SigningEngine().verifyPrepared(app: prepared.app, plan: prepared.parts)
        return try operation(root, report, prepared)
    }

    private static func snapshot(source: URL, destination copy: URL, expected: PackageDigest) throws {
        let fm = FileManager.default
        guard (try source.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
            throw EngineError(.signing, .invalidPackage, "The selected package is not a regular file.")
        }
        guard expected.size > 0, fm.createFile(atPath: copy.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw EngineError(.signing, .invalidPackage, "Could not create the local source snapshot.")
        }
        do {
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: copy)
            defer { try? output.close() }
            var size = 0
            while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                guard chunk.count <= expected.size - size else {
                    throw EngineError(.signing, .invalidPackage, "The package grew after review.")
                }
                try output.write(contentsOf: chunk)
                size += chunk.count
            }
            guard size == expected.size else {
                throw EngineError(.signing, .invalidPackage, "The package length changed after review.")
            }
        }
    }

    /// Review a signed fixture and the selected device using the same prepared-package
    /// reader and local signature checks as signing. All queries are read-only.
    public static func reviewDeviceTrial(signed: MacSignedFixture, review: MacSigningReview,
                                         device: DeviceRecord.ID, transport: DeviceRecord.Transport) async throws -> MacDeviceTrialReview {
        guard signed.device == device else {
            throw EngineError(.connect, .device, "Sign the fixture for this selected device first.")
        }
        let report = try await Task.detached(priority: .utility) {
            try withTrialApp(signed: signed, review: review) { _, report in report }
        }.value
        let inventory = MacCoreDeviceInventory()
        let target = try await inventory.matchProfileTarget(device: device, transport: transport,
                                                            profileDevices: review.profile.devices)
        let installed = try await inventory.inspectApp(device: device, identifier: report.app.identifier)
        _ = try await inventory.matchProfileTarget(device: device, transport: transport,
                                                   profileDevices: review.profile.devices)
        return MacDeviceTrialReview(device: target, transport: transport, source: signed.source,
                                    digest: signed.digest, identifier: report.app.identifier,
                                    version: report.app.version, existing: installed, reviewedAt: Date())
    }

    /// A supervised *fresh* Sentinel trial, not a route-bound production install.
    /// The caller must explicitly disclose that Apple's tool manages the physical route.
    /// A persistent one-shot marker is written before the install command can run.
    /// Even a successful tool exit plus inventory match is not independent signature or data proof.
    public static func runDeviceTrial(signed: MacSignedFixture, review: MacSigningReview,
                                      trial: MacDeviceTrialReview) async throws -> MacDeviceTrialResult {
        guard trial.existing == nil, trial.source == signed.source, trial.digest == signed.digest,
              Date().timeIntervalSince(trial.reviewedAt) >= 0,
              Date().timeIntervalSince(trial.reviewedAt) <= 120 else {
            throw EngineError(.connect, .needsOwner, "Review the fresh Sentinel trial again before dispatch.")
        }
        let inventory = MacCoreDeviceInventory()
        let fresh = try await reviewDeviceTrial(signed: signed, review: review, device: trial.device.id, transport: trial.transport)
        guard fresh.existing == nil, fresh.identifier == trial.identifier,
              fresh.version == trial.version else {
            throw EngineError(.connect, .device, "Sentinel is already installed or the reviewed candidate changed. No installation was attempted.")
        }
        // Recreate the private verified snapshot immediately before the command. No installer
        // receives an arbitrary user path or a package that has not passed local signature checks.
        let status = try await Task.detached(priority: .userInitiated) {
            try withTrialApp(signed: signed, review: review) { app, report in
                guard report.app.identifier == trial.identifier, report.app.version == trial.version,
                      let uuid = UUID(uuidString: trial.device.id.value) else {
                    throw EngineError(.connect, .invalidPackage, "The fixture no longer matches the reviewed trial.")
                }
                try MacCoreDeviceInventory().requireFreshTrialTarget(device: trial.device.id, transport: trial.transport,
                                                                      profileDevices: review.profile.devices, identifier: trial.identifier)
                let artifact = try trialArtifact(app: app, report: report, signed: signed, review: review)
                let root = try SentinelTrialJournal.location(device: trial.device.id, identifier: trial.identifier)
                try SentinelTrialJournal.reserve(root, record: SentinelTrialRecord(artifact: artifact, baseline: nil, recordedAt: Date()))
                if trial.transport == .network { try WirelessTrialGate.requireCableFree() }
                return dispatchTrial(app: app, uuid: uuid)
            }
        }.value
        // Always attempt readback, even when the installer returned an error or timed out.
        // No automatic retry, deletion, or replacement is allowed.
        let observed: DeviceAppObservation?
        let routeStillObserved: Bool
        do {
            observed = try await inventory.inspectApp(device: trial.device.id, identifier: trial.identifier)
            _ = try await inventory.matchProfileTarget(device: trial.device.id, transport: trial.transport,
                                                       profileDevices: review.profile.devices)
            routeStillObserved = true
        } catch {
            return MacDeviceTrialResult(toolReportedSuccess: status, installedObservation: nil, observedRouteAfter: false)
        }
        return MacDeviceTrialResult(toolReportedSuccess: status, installedObservation: observed, observedRouteAfter: routeStillObserved)
    }

    static func withTrialApp<T>(signed: MacSignedFixture, review: MacSigningReview,
                                        operation: (URL, PackageReport) throws -> T) throws -> T {
        guard signed.source == review.source, signed.parts.count == 1,
              let part = signed.parts.first, part.path.isEmpty,
              part.originalIdentifier == review.part.originalIdentifier,
              part.installedIdentifier == review.part.installedIdentifier,
              part.profile == review.profile.metadata,
              review.profile.metadata.expiresAt > Date(),
              review.part.originalIdentifier == "org.continuum.next.sentinel" else {
            throw EngineError(.signing, .profile, "The signed fixture and current reviewed profile do not match.")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("continuum-device-trial-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let copy = root.appendingPathComponent("signed.ipa")
        try snapshot(source: signed.package, destination: copy, expected: signed.digest)
        let report = try ContainerEngine().inspect(copy)
        guard report.digest == signed.digest, report.parts.count == 1,
              report.app.identifier == part.installedIdentifier, report.app.signed else {
            throw EngineError(.signing, .invalidPackage, "The signed archive has changed.")
        }
        let app = try ContainerEngine().unpack(copy, report: report, into: root.appendingPathComponent("unpacked"))
        try SigningEngine().verifySigned(app: app, parts: signed.parts,
                                         profiles: [part.installedIdentifier: review.profile], tool: MacBoundedSigningTool())
        return try operation(app, report)
    }

    static func dispatchTrial(app: URL, uuid: UUID) -> Bool {
        let result = BoundedProcess(executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
                                    arguments: ["devicectl", "device", "install", "app",
                                                "--device", uuid.uuidString, app.path, "--timeout", "90"],
                                    timeout: 105, limit: 128 << 10).run()
        if case .exited(let code, _, _, let truncated) = result, code == 0, !truncated { return true }
        return false
    }

    static func trialArtifact(app: URL, report: PackageReport, signed: MacSignedFixture,
                              review: MacSigningReview) throws -> SentinelTrialArtifact {
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("Info.plist")), format: nil) as? [String: Any]
        guard let version = info?["CFBundleShortVersionString"] as? String,
              let build = info?["CFBundleVersion"] as? String,
              let executable = info?["CFBundleExecutable"] as? String,
              !executable.isEmpty, !executable.contains("/"), executable != ".", executable != ".." else {
            throw EngineError(.signing, .invalidPackage, "The fixture version or executable is missing.")
        }
        let input = try FileHandle(forReadingFrom: app.appendingPathComponent(executable))
        defer { try? input.close() }
        var hash = SHA256(), total = 0
        while let chunk = try input.read(upToCount: 64 * 1024), !chunk.isEmpty {
            guard chunk.count <= 64 * 1024 * 1024 - total else { throw SentinelTrialJournal.failure() }
            hash.update(data: chunk)
            total += chunk.count
        }
        guard total > 0 else { throw SentinelTrialJournal.failure() }
        let entitlements = try review.profile.entitlements(for: report.app.identifier).mapValues(\.object)
        let canonical = try JSONSerialization.data(withJSONObject: entitlements, options: [.sortedKeys])
        guard let certificate = review.profile.certificates.first(where: {
            Insecure.SHA1.hash(data: $0).map { String(format: "%02x", $0) }.joined() == review.identity.id
        }) else { throw SentinelTrialJournal.failure() }
        let identity = try Profile.identity(certificate: certificate, team: review.profile.metadata.team, keyReference: review.identity.id)
        return SentinelTrialArtifact(source: signed.source, signed: signed.digest, identifier: report.app.identifier,
                                     version: version, build: build,
                                     executableSHA256: hash.finalize().map { String(format: "%02x", $0) }.joined(),
                                     profileSHA256: review.profileDigest.sha256, profileExpiry: review.profile.metadata.expiresAt,
                                     certificateExpiry: identity.expiresAt, identity: review.identity.id, team: review.profile.metadata.team,
                                     entitlementSHA256: SentinelTrialJournal.digest(canonical))
    }
}

/// The original bounded host runner, adapted to SigningEngine's Tool protocol.
/// Invoked only by the explicitly confirmed local Sentinel signing workflow.
public struct MacBoundedSigningTool: Tool {
    public init() {}
    public func run(_ program: String, _ arguments: [String]) throws -> (status: Int32, output: Data) {
        guard program == "/usr/bin/codesign" else {
            throw EngineError(.signing, .unsupported, "Unexpected signing tool.")
        }
        return try execute(program, arguments, directory: nil)
    }

    public func packPayload(from root: URL, into package: URL) throws -> (status: Int32, output: Data) {
        try execute("/usr/bin/zip", ["-q", "-r", "-X", package.path, "Payload"], directory: root)
    }

    private func execute(_ program: String, _ arguments: [String], directory: URL?) throws -> (status: Int32, output: Data) {
        let result = BoundedProcess(executable: URL(fileURLWithPath: program), arguments: arguments,
                                    timeout: 120, limit: 256 << 10, currentDirectory: directory).run()
        guard case let .exited(status, output, _, truncated) = result, !truncated else {
            throw EngineError(.signing, .internalFailure, "The local signing tool did not complete.")
        }
        return (status, output)
    }
}
#endif
