import ContinuumCore
import CryptoKit
import Foundation

/// Offline preparation for the first native install. This is not a signature
/// verifier, authenticated device session, owner approval or dispatch permit.
public enum InstallPreflight {
    public struct Summary: Equatable, Sendable {
        public let planID: UUID
        public let device: DeviceRecord.ID
        public let transport: DeviceRecord.Transport
        public let artifact: PackageDigest
        public let expectedIdentifiers: [String]
        /// Derived from planned metadata, not verified device readback.
        public let plannedExpiry: Date
    }

    public static func check(_ plan: InstallPlan, package: URL, now: Date = Date()) throws -> Summary {
        func refuse(_ kind: EngineError.Kind, _ why: String) -> EngineError {
            EngineError(.connect, kind, why)
        }
        guard plan.schema == ContractVersion.current, plan.mode == .native,
              let transport = plan.transport, transport == .usb || transport == .network,
              !plan.device.value.isEmpty else {
            throw refuse(.transport, "A native install plan must specify the exact USB or network route.")
        }
        guard let expected = plan.signedPackage, valid(expected), valid(plan.source) else {
            throw refuse(.invalidPackage, "The plan must bind the signed artifact separately from the source.")
        }
        guard let identity = plan.identity, !identity.team.isEmpty, !identity.certificateSerial.isEmpty,
              identity.expiresAt > now, identity.expiresAt.timeIntervalSinceReferenceDate.isFinite else {
            throw refuse(.identity, "A valid planned signing identity is required.")
        }
        let parts = plan.parts
        guard parts.filter({ $0.path.isEmpty }).count == 1,
              Set(parts.map(\.path)).count == parts.count,
              Set(parts.map(\.installedIdentifier)).count == parts.count,
              parts.allSatisfy({ !$0.originalIdentifier.isEmpty && !$0.installedIdentifier.isEmpty && safePath($0.path) }) else {
            throw refuse(.identity, "Planned bundle parts are missing or ambiguous.")
        }
        var expiry = identity.expiresAt
        for part in parts {
            guard let profile = part.profile, profile.team == identity.team,
                  profile.applicationIdentifier == identity.team + "." + part.installedIdentifier,
                  profile.expiresAt > now, profile.expiresAt.timeIntervalSinceReferenceDate.isFinite,
                  profile.certificateSerials.contains(where: { $0.caseInsensitiveCompare(identity.certificateSerial) == .orderedSame }),
                  profile.deviceCount > 0 else {
                throw refuse(.profile, "A planned part lacks matching explicit profile metadata.")
            }
            expiry = min(expiry, profile.expiresAt)
        }
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: package) }
        catch { throw refuse(.invalidPackage, "The signed artifact could not be opened.") }
        defer { try? handle.close() }
        var hasher = SHA256(), total = 0
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            guard chunk.count <= expected.size - total else {
                throw refuse(.invalidPackage, "Signed artifact is larger than the plan.")
            }
            hasher.update(data: chunk)
            total += chunk.count
        }
        let actual = PackageDigest(size: total, sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined())
        guard actual.size == expected.size, actual.sha256 == expected.sha256 else {
            throw refuse(.invalidPackage, "Signed artifact does not match its planned fingerprint.")
        }
        return Summary(planID: plan.id, device: plan.device, transport: transport, artifact: actual,
                       expectedIdentifiers: parts.map(\.installedIdentifier), plannedExpiry: expiry)
    }

    private static func valid(_ digest: PackageDigest) -> Bool {
        digest.size > 0 && digest.sha256.utf8.count == 64 &&
            digest.sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func safePath(_ path: String) -> Bool {
        if path.isEmpty { return true }
        guard !path.contains("\\"), !path.contains("\0") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}
