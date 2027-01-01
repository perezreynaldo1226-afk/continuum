import CryptoKit
import Foundation

// A deliberately limited offline rehearsal for a one-part test app. The adapter receives
// in-memory bytes, not a source path, account, device handle or private key. Its returned
// archive is untrusted. Passing these checks is NOT signature verification or permission
// to install. There is no production adapter and no integration with OperationCoordinator.
public protocol MockSigningAdapter {
    func candidate(for source: Data) throws -> Data
}

public enum SigningRehearsalProblem: Error, Equatable, Sendable {
    case invalidPlan
    case packageTooLarge
    case sourceMismatch
    case unsupportedPackage
    case adapterFailed
    case unchangedCandidate
    case changedBundle
    case changedResources
    case missingSignatureFiles
    case profileMismatch
}

// A structurally matched mock candidate, not usable as authorization. This type does
// not carry candidate bytes or produce an InstallPlan with a signed digest.
public struct SigningRehearsalReport: Equatable, Sendable {
    public let planDigest: String
    public let originalSHA256: String
    public let candidateSHA256: String
    public let candidateSize: Int
    public let signatureVerified = false
    public let installEligible = false
}

public enum SigningRehearsal {
    // Small disposable fixtures only. Real packages need a private on-disk snapshot,
    // trusted extraction and validated system signing; this deliberately does none.
    public static let largest = 32 * 1024 * 1024

    public static func run(original: Data, plan: InstallPlan, adapter: MockSigningAdapter) throws -> SigningRehearsalReport {
        guard plan.signedSHA256 == nil, !plan.device.isEmpty,
              validDigest(plan.packageSHA256), validDigest(plan.signerSHA256),
              plan.profiles.count == 1, let profileDigest = plan.profiles["host"], validDigest(profileDigest)
        else { throw SigningRehearsalProblem.invalidPlan }
        guard original.count <= largest else { throw SigningRehearsalProblem.packageTooLarge }
        // Force a byte snapshot, including when the caller supplied mapped or bridged data.
        let snapshot = original.withUnsafeBytes { Data($0) }
        let originalDigest = digest(snapshot)
        guard originalDigest == plan.packageSHA256 else { throw SigningRehearsalProblem.sourceMismatch }
        let before = try inspect(snapshot)
        guard before.evidence.app.identifier == plan.appIdentifier,
              before.evidence.app.version == plan.version, before.evidence.app.build == plan.build
        else { throw SigningRehearsalProblem.sourceMismatch }

        let result: Data
        do { result = try adapter.candidate(for: snapshot) }
        catch { throw SigningRehearsalProblem.adapterFailed }
        guard result.count <= largest else { throw SigningRehearsalProblem.packageTooLarge }
        let readback = result.withUnsafeBytes { Data($0) }
        let after = try inspect(readback)
        let candidateDigest = digest(readback)
        guard candidateDigest != originalDigest else { throw SigningRehearsalProblem.unchangedCandidate }
        guard before.evidence.appName == after.evidence.appName, before.evidence.app == after.evidence.app
        else { throw SigningRehearsalProblem.changedBundle }
        guard before.resources == after.resources else { throw SigningRehearsalProblem.changedResources }
        guard let program = before.program, let replacement = after.program, program != replacement else {
            throw SigningRehearsalProblem.unchangedCandidate
        }
        guard let seal = after.seal, !seal.isEmpty, let profile = after.profile, !profile.isEmpty else {
            throw SigningRehearsalProblem.missingSignatureFiles
        }
        guard digest(profile) == profileDigest else { throw SigningRehearsalProblem.profileMismatch }

        // Neither a CodeResources file nor a matching profile hash authenticates anything.
        // The next, separate verifier must authenticate CMS, check the exact signing leaf,
        // verify code and sealed resources, and compare actual entitlements to the plan.
        return SigningRehearsalReport(planDigest: plan.digest, originalSHA256: originalDigest,
                                      candidateSHA256: candidateDigest, candidateSize: readback.count)
    }

    // Qualification of the exact original and signed archive under a final
    // plan. This is not a signer or a device adapter; the report cannot grant
    // permission to install. The mock structural checks are reused without
    // calling any external adapter.
    public static func qualifyEquivalence(original: Data, candidate: Data, plan: InstallPlan) throws -> SigningEquivalenceReport {
        guard original.count <= largest, candidate.count <= largest else {
            throw SigningRehearsalProblem.packageTooLarge
        }
        let source = original.withUnsafeBytes { Data($0) }
        let signed = candidate.withUnsafeBytes { Data($0) }
        guard let expected = plan.signedSHA256, digest(signed) == expected else {
            throw SigningRehearsalProblem.sourceMismatch
        }
        var structuralPlan = plan
        structuralPlan.signedSHA256 = nil
        _ = try run(original: source, plan: structuralPlan, adapter: FixedCandidate(bytes: signed))
        guard let a = try inspect(source).program, let b = try inspect(signed).program else {
            throw SigningRehearsalProblem.unsupportedPackage
        }
        return try SigningEquivalence.compare(original: a, candidate: b)
    }

    private struct FixedCandidate: MockSigningAdapter {
        let bytes: Data
        func candidate(for source: Data) throws -> Data { bytes }
    }

    private struct Snapshot {
        let evidence: PackageEvidence
        var resources: [String: String] = [:]
        var program: Data?
        var profile: Data?
        var seal: Data?
    }

    private static func inspect(_ bytes: Data) throws -> Snapshot {
        var limits = ZipLimits()
        limits.entries = 1024
        limits.total = UInt64(largest)
        limits.read = largest
        let evidence = try PackageInspection.inspect(data: bytes, limits: limits)
        guard evidence.extensions.isEmpty, evidence.frameworks == 0 else { throw SigningRehearsalProblem.unsupportedPackage }
        let zip = try ZipArchive(data: bytes, limits: limits)
        let root = "Payload/\(evidence.appName)/"
        let program = root + evidence.app.executable
        let profile = root + "embedded.mobileprovision"
        let seal = root + "_CodeSignature/CodeResources"
        guard Set([program, profile, seal, root + "Info.plist"]).count == 4 else {
            throw SigningRehearsalProblem.unsupportedPackage
        }
        var record = Snapshot(evidence: evidence)
        for entry in zip.entries {
            if entry.isDirectory {
                // Flat app fixtures only, no nested app, extension, framework or resource bundle.
                guard ["Payload/", root, root + "_CodeSignature/"].contains(entry.name) else {
                    throw SigningRehearsalProblem.unsupportedPackage
                }
                continue
            }
            guard entry.name.hasPrefix(root) else { throw SigningRehearsalProblem.unsupportedPackage }
            let data = try zip.read(entry)
            switch entry.name {
            case program: record.program = data
            case profile: record.profile = data
            case seal: record.seal = data
            default:
                let name = entry.name.dropFirst(root.count)
                guard !name.contains("/"), !name.lowercased().hasSuffix(".dylib"),
                      !name.lowercased().hasSuffix(".so") else { throw SigningRehearsalProblem.unsupportedPackage }
                // Reject additional recognizable Mach-O files rather than silently omit them.
                let magic = Array(data.prefix(4))
                let executableMagics: [[UInt8]] = [
                    [0xCF, 0xFA, 0xED, 0xFE], [0xCE, 0xFA, 0xED, 0xFE],
                    [0xFE, 0xED, 0xFA, 0xCF], [0xFE, 0xED, 0xFA, 0xCE],
                    [0xCA, 0xFE, 0xBA, 0xBE], [0xCA, 0xFE, 0xBA, 0xBF],
                    [0xBE, 0xBA, 0xFE, 0xCA], [0xBF, 0xBA, 0xFE, 0xCA]
                ]
                guard !executableMagics.contains(magic) else { throw SigningRehearsalProblem.unsupportedPackage }
                record.resources[entry.name] = digest(data)
            }
        }
        return record
    }

    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}
