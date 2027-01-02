#if os(macOS)
import ConnectEngine
import ContainerEngine
import ContinuumCore
import CryptoKit
import Foundation
import Darwin
import Security
import SigningEngine

public struct MacBootstrapSigningReview: Sendable {
    public let plan: MacBootstrapReview
    public let profile: Profile
    public let entitlementCount: Int
    public let reviewedAt: Date
}

public struct MacBootstrapSignedArtifact: Sendable {
    public let package: URL
    public let digest: PackageDigest
    public let parts: [PlannedPart]
    public let review: MacBootstrapSigningReview
}

public struct MacBootstrapInstallReview: Sendable {
    public let identifier: String
    public let version: String
    public let build: String
    public let digest: PackageDigest
    public let device: DeviceRecord.ID
    public let reviewedAt: Date
}

public struct MacBootstrapInstallResult: Sendable {
    public let toolReportedSuccess: Bool
    public let observation: DeviceAppObservation?
    public let routeObservedAfter: Bool
    // A list observation is never proof of device acceptance or data integrity.
}

public enum MacBootstrapSigning {
    private static func refusal(_ message: String) -> EngineError { EngineError(.signing, .profile, message) }

    public static func review(plan: MacBootstrapReview, profileFile: URL) throws -> MacBootstrapSigningReview {
        let handle = try FileHandle(forReadingFrom: profileFile)
        defer { try? handle.close() }
        var bytes = Data()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            guard chunk.count <= 4 * 1024 * 1024 - bytes.count else { throw refusal("Profile too large.") }
            bytes.append(chunk)
        }
        return try review(plan: plan, profileBytes: bytes)
    }

    /// Same authenticated readback for the account-returned bytes, without a manual file.
    public static func review(plan: MacBootstrapReview, profileBytes bytes: Data) throws -> MacBootstrapSigningReview {
        guard plan.pin.hostedGroupContract, plan.parts.count == 1, let part = plan.parts.first,
              !bytes.isEmpty, bytes.count <= 4 * 1024 * 1024 else {
            throw refusal("The pinned source or profile bytes are not eligible.")
        }
        let profile = try Profile.decodeContinuumBootstrap(bytes)
        guard profile.metadata.team == plan.team else { throw refusal("The profile and planned team differ.") }
        let entitlements = try SigningEntitlementPolicy.continuumHostedRoot.entitlements(profile: profile, part: part)
        guard case .array(let groups)? = entitlements["keychain-access-groups"], groups.count == 17 else {
            throw refusal("The profile cannot grant the required 17 groups.")
        }
        _ = try validateCertificate(plan: plan, profile: profile)
        // Resolve the selected hardware device from the authenticated profile;
        // refuse an existing installation of this exact new identifier.
        _ = try target(plan: plan, profile: profile)
        return MacBootstrapSigningReview(plan: plan, profile: profile, entitlementCount: groups.count, reviewedAt: Date())
    }

    private static func validateCertificate(plan: MacBootstrapReview, profile: Profile) throws -> Data {
        guard try LocalSigningInventory.list().contains(plan.identity),
              let der = profile.certificates.first(where: {
                  Insecure.SHA1.hash(data: $0).map { String(format: "%02x", $0) }.joined() == plan.identity.id
              }),
              let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
            throw refusal("The reviewed local identity is not in this profile.")
        }
        _ = try Profile.identity(certificate: der, team: plan.team, keyReference: plan.identity.id)
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificate, SecPolicyCreateWithProperties(kSecPolicyAppleCodeSigning, nil), &trust) == errSecSuccess,
              let trust, SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else { throw refusal("The development certificate trust check failed.") }
        return der
    }

    private static func target(plan: MacBootstrapReview, profile: Profile) throws -> String {
        guard let part = plan.parts.first else { throw refusal("No reviewed root.") }
        let der = try validateCertificate(plan: plan, profile: profile)
        let inventory = MacCoreDeviceInventory()
        let udid = try inventory.signingProfileDevice(device: plan.device, transport: .usb, profileDevices: profile.devices)
        guard profile.mismatches(signing: part.installedIdentifier, certificate: der, device: udid,
                                 minimumValidity: 300).isEmpty else { throw refusal("Profile does not fit the selected device or identity.") }
        try inventory.requireFreshTrialTarget(device: plan.device, transport: .usb, profileDevices: profile.devices, identifier: part.installedIdentifier)
        return udid
    }

    private static func validateBuild(app: URL, pin: BundledPhonePin) throws {
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("Info.plist")), format: nil) as? [String: Any]
        guard info?["CFBundleVersion"] as? String == pin.build else { throw refusal("The executable bundle build changed.") }
    }

    private static func requireLeaf(app: URL, report: PackageReport, identity: LocalSigningIdentity) throws {
        guard identity.id.utf8.count == 40, identity.id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw refusal("The selected certificate hash is malformed.")
        }
        let requirement = "certificate leaf = H\"" + identity.id + "\""
        for part in report.parts {
            let path = part.path.isEmpty ? app.path : app.appendingPathComponent(part.path).path
            let result = try MacBoundedSigningTool().run("/usr/bin/codesign", ["--verify", "--strict", "-R", requirement, path])
            guard result.status == 0 else { throw refusal("The signed part did not match the reviewed leaf certificate.") }
        }
    }

    /// Development-only entry point. Verification above never authorizes signing.
    /// Normal builds refuse before touching a keychain or writing an artifact.
    public static func sign(resources: URL, review: MacBootstrapSigningReview, outputDirectory: URL,
                            ownerConfirmed: Bool) throws -> MacBootstrapSignedArtifact {
        #if CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL
        let plan = review.plan
        let age = Date().timeIntervalSince(review.reviewedAt)
        guard ownerConfirmed, age >= 0, age <= 120, plan.pin.hostedGroupContract,
              plan.parts.count == 1, let part = plan.parts.first else { throw refusal("Review and confirm the exact signing inputs again.") }
        let profile = try Profile.decodeContinuumBootstrap(review.profile.data)
        let device = try target(plan: plan, profile: profile)
        let artifact = try BundledPhoneArtifact.verify(resources: resources, expected: plan.pin)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("continuum-bootstrap-sign-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source.ipa")
        try fm.copyItem(at: artifact.url, to: source)
        let report = try ContainerEngine().inspect(source)
        let parts = try MacBootstrapWorkflow.plan(report: report, pin: plan.pin, team: plan.team)
        guard report == plan.report, parts == plan.parts else { throw refusal("The bundled package or planned identifiers changed.") }
        let app = try ContainerEngine().unpack(source, report: report, into: root.appendingPathComponent("unpacked"))
        try validateBuild(app: app, pin: plan.pin)
        let prepared = try SigningEngine().prepare(app: app, report: report, plan: parts)
        let archive = root.appendingPathComponent("signed.ipa")
        let profiles = [part.installedIdentifier: profile]
        let signed = try SigningEngine().sign(prepared, report: report, identity: plan.identity.id, profiles: profiles,
            device: device, minimumValidity: 300, into: archive, tool: MacBoundedSigningTool(), entitlementPolicy: .continuumHostedRoot)
        try withVerifiedArchive(package: archive, digest: signed.digest, parts: signed.parts,
                                review: review) { _, _ in () }
        let output = outputDirectory.appendingPathComponent("ContinuumNext-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: output, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let destination = output.appendingPathComponent("Continuum.ipa")
            try fm.copyItem(at: archive, to: destination)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            guard try ContainerEngine.digestOf(destination) == signed.digest else { throw refusal("The saved archive changed.") }
            return MacBootstrapSignedArtifact(package: destination, digest: signed.digest, parts: signed.parts, review: review)
        } catch {
            try? fm.removeItem(at: output)
            throw error
        }
        #else
        throw refusal("Continuum signing trial is disabled in this build.")
        #endif
    }

    private static func withVerifiedArchive<T>(package: URL, digest: PackageDigest, parts: [PlannedPart],
                                               review: MacBootstrapSigningReview, body: (URL, PackageReport) throws -> T) throws -> T {
        let plan = review.plan
        guard parts.count == 1, let part = parts.first, let expected = plan.parts.first,
              part.originalIdentifier == expected.originalIdentifier, part.installedIdentifier == expected.installedIdentifier,
              part.path == expected.path, part.profile == review.profile.metadata,
              plan.pin.hostedGroupContract else { throw refusal("The signed plan changed.") }
        let profile = try Profile.decodeContinuumBootstrap(review.profile.data)
        _ = try validateCertificate(plan: plan, profile: profile)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("continuum-bootstrap-readback-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let copy = root.appendingPathComponent("signed.ipa")
        try fm.copyItem(at: package, to: copy)
        let report = try ContainerEngine().inspect(copy)
        guard report.digest == digest, report.app.identifier == part.installedIdentifier,
              report.app.version == plan.pin.version, report.app.signed,
              report.parts.filter({ $0.kind != .framework }).count == 1,
              Set(report.parts.filter({ $0.kind == .framework }).map(\.path)) ==
              Set(plan.report.parts.filter({ $0.kind == .framework }).map(\.path)) else { throw refusal("The signed archive does not match the reviewed bundle.") }
        let app = try ContainerEngine().unpack(copy, report: report, into: root.appendingPathComponent("unpacked"))
        try validateBuild(app: app, pin: plan.pin)
        try SigningEngine().verifySigned(app: app, parts: parts, profiles: [part.installedIdentifier: profile],
                                        tool: MacBoundedSigningTool(), entitlementPolicy: .continuumHostedRoot)
        try requireLeaf(app: app, report: report, identity: plan.identity)
        return try body(app, report)
    }

    /// Real read-only install preflight for the new app. Free app slots and
    /// separate first-install consent still need independent confirmation.
    public static func reviewInstall(_ signed: MacBootstrapSignedArtifact) throws -> MacBootstrapInstallReview {
        try withVerifiedArchive(package: signed.package, digest: signed.digest, parts: signed.parts, review: signed.review) { _, report in
            _ = try target(plan: signed.review.plan, profile: signed.review.profile)
            return MacBootstrapInstallReview(identifier: report.app.identifier,
                version: signed.review.plan.pin.version, build: signed.review.plan.pin.build, digest: signed.digest,
                device: signed.review.plan.device, reviewedAt: Date())
        }
    }
    /// Reserving a fresh-install attempt does not imply dispatch or success.
    /// Key only by opaque CoreDevice ID and exact new identifier (hashed).
    /// Successful or uncertain attempts both remain reserved, including restarts.
    public static func reserveInstall(device: DeviceRecord.ID, identifier: String, directory: URL) throws {
        let key = try installAttemptKey(device: device, identifier: identifier)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let marker = directory.appendingPathComponent(key + ".attempt")
        let fd = open(marker.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw refusal("A prior install attempt is reserved; reconcile before proceeding.") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw refusal("Install attempt could not be reserved.") }
        let parent = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw refusal("Install reservation directory could not be opened.") }
        defer { close(parent) }
        guard fsync(parent) == 0 else { throw refusal("Install reservation could not be confirmed.") }
    }

    private static func installAttemptKey(device: DeviceRecord.ID, identifier: String) throws -> String {
        let prefix = "org.continuum.next."
        let suffix = identifier.dropFirst(prefix.count)
        guard UUID(uuidString: device.value) != nil, identifier.hasPrefix(prefix), suffix.utf8.count == 10,
              suffix.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else { throw refusal("Invalid setup attempt scope.") }
        return SHA256.hash(data: Data((device.value.lowercased() + "\\n" + identifier).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// A reserved attempt alone proves nothing about whether installation happened.
    public static func hasInstallReservation(device: DeviceRecord.ID, identifier: String, directory: URL) throws -> Bool {
        let marker = directory.appendingPathComponent(try installAttemptKey(device: device, identifier: identifier) + ".attempt")
        let fd = open(marker.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return false }
        guard fd >= 0 else { throw refusal("Install reservation could not be inspected.") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1,
              info.st_size == 0 else { throw refusal("Install reservation is invalid.") }
        return true
    }

    public static func observeReservedInstall(plan: MacBootstrapReview) async throws -> String {
        #if CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL
        guard plan.parts.count == 1, let part = plan.parts.first,
              part.originalIdentifier == "org.continuum.next", part.installedIdentifier == "org.continuum.next." + plan.team,
              let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { throw refusal("Invalid setup scope.") }
        let directory = root.appendingPathComponent("ContinuumNext/bootstrap-install-attempts", isDirectory: true)
        guard try hasInstallReservation(device: plan.device, identifier: part.installedIdentifier, directory: directory) else {
            return "No local install attempt reserved for this device and App ID."
        }
        let inventory = MacCoreDeviceInventory()
        let before = try await Task.detached(priority: .utility) { try inventory.provisioningDevice(device: plan.device) }.value
        let observation = try await inventory.inspectApp(device: plan.device, identifier: part.installedIdentifier)
        let after = try await Task.detached(priority: .utility) { try inventory.provisioningDevice(device: plan.device) }.value
        guard before == after else { throw refusal("USB device selection changed.") }
        if let observation, observation.version == plan.pin.version, observation.build == plan.pin.build,
           observation.builtByDeveloper == true {
            return "Reserved attempt; matching development app listed. Launch, installed signature and profile still unproven. Do not retry."
        }
        return "Reserved attempt; expected app not confirmed. Outcome remains unknown. Do not retry."
        #else
        throw refusal("Setup review is disabled.")
        #endif
    }

    /// Explicit owner attestation is not an automated slot measurement.
    /// This extra build flag is separate from the underlying installer.
    public static func installWithOwnerSlotAttestation(_ signed: MacBootstrapSignedArtifact,
        reviewed: MacBootstrapInstallReview, slotAttestation: String, typedConsent: String) async throws -> MacBootstrapInstallResult {
        #if CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL && CONTINUUM_ENABLE_BOOTSTRAP_INSTALL_TRIAL && CONTINUUM_ENABLE_BOOTSTRAP_OWNER_SLOT_TRIAL
        guard slotAttestation == "SLOT VERIFIED" else { throw refusal("An independent slot check is required.") }
        return try await dispatchAfterSlotAttestation(signed, reviewed: reviewed, typedConsent: typedConsent)
        #else
        throw refusal("Owner-attested first-install trial is disabled.")
        #endif
    }

    /// The tool's claimed result and inventory observation are intentionally
    /// separate. Neither establishes launch, exact bytes, data or profile expiry.
    public static func installObservationMessage(_ result: MacBootstrapInstallResult, expected: MacBootstrapInstallReview) -> String {
        let tool = result.toolReportedSuccess ? "Installer reported success." : "Installer did not report success."
        guard result.routeObservedAfter, let app = result.observation,
              app.device == expected.device, app.identifier == expected.identifier,
              app.version == expected.version, app.build == expected.build, app.builtByDeveloper == true else {
            return tool + " Matching app and route not confirmed. Do not retry; inspect the device."
        }
        return tool + " Matching development app listed. Launch and installed signature are not proven. Do not repeat installation."
    }

    /// Separately compiled underlying installer.
    /// Only the exact owner-slot attestation entry point may call this method.
    /// Apple owns the actual transport: USB observation is not an atomic route lock.
    /// No existing installation is knowingly replaced, no uninstall, no retry.
    private static func dispatchAfterSlotAttestation(_ signed: MacBootstrapSignedArtifact, reviewed: MacBootstrapInstallReview,
                                                      typedConsent: String) async throws -> MacBootstrapInstallResult {
        #if CONTINUUM_ENABLE_BOOTSTRAP_INSTALL_TRIAL && CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL && CONTINUUM_ENABLE_BOOTSTRAP_OWNER_SLOT_TRIAL
        let plan = signed.review.plan
        let age = Date().timeIntervalSince(reviewed.reviewedAt)
        guard typedConsent == "INSTALL CONTINUUM", age >= 0, age <= 120,
              reviewed.digest == signed.digest, reviewed.device == plan.device,
              reviewed.identifier == plan.parts.first?.installedIdentifier,
              reviewed.version == plan.pin.version, reviewed.build == plan.pin.build,
              let uuid = UUID(uuidString: reviewed.device.value),
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw refusal("Confirm a fresh reviewed setup and an available app slot before dispatch.")
        }
        let directory = support.appendingPathComponent("ContinuumNext/bootstrap-install-attempts", isDirectory: true)
        let success = try await Task.detached(priority: .userInitiated) {
            try withVerifiedArchive(package: signed.package, digest: signed.digest, parts: signed.parts,
                                    review: signed.review) { app, report in
                guard report.app.identifier == reviewed.identifier else { throw refusal("The reviewed identifier changed.") }
                _ = try target(plan: plan, profile: signed.review.profile)
                try reserveInstall(device: reviewed.device, identifier: reviewed.identifier, directory: directory)
                return MacSigningWorkflow.dispatchTrial(app: app, uuid: uuid)
            }
        }.value
        let inventory = MacCoreDeviceInventory()
        do {
            let observation = try await inventory.inspectApp(device: reviewed.device, identifier: reviewed.identifier)
            _ = try await inventory.matchProfileTarget(device: reviewed.device, transport: .usb,
                                                        profileDevices: signed.review.profile.devices)
            return MacBootstrapInstallResult(toolReportedSuccess: success, observation: observation, routeObservedAfter: true)
        } catch {
            return MacBootstrapInstallResult(toolReportedSuccess: success, observation: nil, routeObservedAfter: false)
        }
        #else
        throw refusal("Continuum installation trial is disabled in this build.")
        #endif
    }
}
#endif
