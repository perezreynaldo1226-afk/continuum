#if os(macOS)
import AccountEngine
import ContinuumCore
import ContainerEngine
import Foundation
import SigningEngine

/// Exact local preparation receipt. This is not authorization to provision or install.
public struct MacBootstrapReview: Sendable {
    public let pin: BundledPhonePin
    public let report: PackageReport
    public let parts: [PlannedPart]
    public let identity: LocalSigningIdentity
    public let team: String
    public let device: DeviceRecord.ID
    public let removedSignatureFiles: Int
}

public struct MacBootstrapAccountCheck: Equatable, Sendable {
    public let missing: [String]
    public let remaining: Int?
    public let unsettled: [String]
    public let snapshotAt: Date

    public var canFitAppIDs: Bool {
        unsettled.isEmpty && (missing.isEmpty || (remaining.map { $0 >= missing.count } ?? false))
    }
}

public enum MacBootstrapWorkflow {
    /// No generic app can enter the bootstrap path, even if a supplied package
    /// report appears to match other metadata.
    public static func plan(report: PackageReport, pin: BundledPhonePin, team: String) throws -> [PlannedPart] {
        guard report.digest == PackageDigest(size: pin.size, sha256: pin.sha256),
              pin.identifier == "org.continuum.next",
              report.parts.filter({ $0.kind == .app }).count == 1,
              report.app.identifier == pin.identifier, report.app.version == pin.version,
              report.app.path.isEmpty, !report.app.signed, !report.parts.contains(where: \.encrypted),
              report.app.architectures.contains("arm64"),
              case .success? = ContainerEngine().assess(report)[.native] else {
            throw EngineError(.signing, .invalidPackage, "Only the exact bundled unsigned Continuum can be prepared here.")
        }
        return try SigningEngine().plan(report, team: team, existing: [:])
    }

    /// Reverify the compiled pin at the time of preparation and operate only on
    /// a private copy. Check the actual CFBundleVersion, not just its manifest.
    /// The prepared tree is discarded; no signature, archive or profile is produced.
    public static func prepare(resources: URL, pin: BundledPhonePin, team: String,
                               identity: LocalSigningIdentity, device: DeviceRecord) throws -> MacBootstrapReview {
        guard device.transports == [.usb],
              identity.label.hasPrefix("Apple Development:") || identity.label.hasPrefix("iPhone Developer:"),
              try LocalSigningInventory.list().contains(identity) else {
            throw EngineError(.signing, .identity, "Select an existing development identity and a USB device.")
        }
        let artifact = try BundledPhoneArtifact.verify(resources: resources, expected: pin)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("continuum-bootstrap-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let copy = root.appendingPathComponent("source.ipa")
        try fm.copyItem(at: artifact.url, to: copy)
        let report = try ContainerEngine().inspect(copy)
        let parts = try plan(report: report, pin: pin, team: team)
        let app = try ContainerEngine().unpack(copy, report: report, into: root.appendingPathComponent("staged"))
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("Info.plist")),
                                                              format: nil) as? [String: Any]
        guard info?["CFBundleVersion"] as? String == pin.build else {
            throw EngineError(.signing, .invalidPackage, "The included app build does not match its pin.")
        }
        let prepared = try SigningEngine().prepare(app: app, report: report, plan: parts)
        try SigningEngine().verifyPrepared(app: prepared.app, plan: parts)
        guard try ContainerEngine.digestOf(copy) == artifact.digest else {
            throw EngineError(.signing, .invalidPackage, "The private source changed during preparation.")
        }
        return MacBootstrapReview(pin: pin, report: report, parts: parts, identity: identity, team: team,
                                  device: device.id, removedSignatureFiles: prepared.removed.count)
    }

    /// Advises about App ID capacity only. No assumptions about active app slots,
    /// existing installations, certificate ownership, or actual profile capability.
    public static func accountCheck(parts: [PlannedPart], team: String, snapshot: PortalSnapshot,
                                    pending: [AppIDRequest], now: Date) throws -> MacBootstrapAccountCheck {
        let ids = parts.map(\.installedIdentifier)
        guard !ids.isEmpty, Set(ids.map { $0.lowercased() }).count == ids.count,
              snapshot.isCurrent(team, at: now),
              snapshot.remaining.map({ $0 >= 0 }) ?? true else { throw AccountError.portalUnusable }
        let missing = ids.filter { !snapshot.contains($0) }
        let unsettled = pending.filter { $0.team == team }.map(\.identifier)
        return MacBootstrapAccountCheck(missing: missing, remaining: snapshot.remaining,
                                        unsettled: unsettled, snapshotAt: snapshot.takenAt)
    }
}
#endif
