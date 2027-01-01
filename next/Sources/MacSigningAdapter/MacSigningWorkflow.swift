#if os(macOS)
import ConnectEngine
import ContainerEngine
import ContinuumCore
import CryptoKit
import Foundation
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
              profile.certificates.contains(where: { Insecure.SHA1.hash(data: $0).map { String(format: "%02x", $0) }.joined() == identity.id }) else {
            throw EngineError(.signing, .profile, "The exact App ID and selected certificate must match the profile.")
        }
        let digest = PackageDigest(size: profile.data.count,
                                   sha256: SHA256.hash(data: profile.data).map { String(format: "%02x", $0) }.joined())
        return MacSigningReview(source: report.digest, identity: identity, profileDigest: digest, profile: profile, part: part)
    }

    /// Runs the real existing unpack/prepare/readback code on a private temporary snapshot.
    /// No signing tool is invoked and no unsigned or signed output is retained.
    public static func prepare(source: URL, review: MacSigningReview) throws -> UnsignedPreparationResult {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("continuum-signing-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let copy = root.appendingPathComponent("source.ipa")
        guard (try source.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
            throw EngineError(.signing, .invalidPackage, "The selected package is not a regular file.")
        }
        guard review.source.size > 0, fm.createFile(atPath: copy.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw EngineError(.signing, .invalidPackage, "Could not create the local source snapshot.")
        }
        do {
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: copy)
            defer { try? output.close() }
            var size = 0
            while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                guard chunk.count <= review.source.size - size else {
                    throw EngineError(.signing, .invalidPackage, "The package grew after review.")
                }
                try output.write(contentsOf: chunk)
                size += chunk.count
            }
            guard size == review.source.size else {
                throw EngineError(.signing, .invalidPackage, "The package length changed after review.")
            }
        }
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
        return UnsignedPreparationResult(source: report.digest, installedIdentifier: review.part.installedIdentifier,
                                         removedSignatureFiles: prepared.removed.count)
    }
}

/// The original bounded host runner, adapted to SigningEngine's Tool protocol.
/// No invocation is wired to the UI until the real fixture's signing evidence
/// and explicit local test approval are available.
public struct MacBoundedSigningTool: Tool {
    public init() {}
    public func run(_ program: String, _ arguments: [String]) throws -> (status: Int32, output: Data) {
        guard ["/usr/bin/codesign", "/usr/bin/ditto"].contains(program) else {
            throw EngineError(.signing, .unsupported, "Unexpected signing tool.")
        }
        let result = BoundedProcess(executable: URL(fileURLWithPath: program), arguments: arguments,
                                    timeout: 120, limit: 256 << 10).run()
        guard case let .exited(status, output, _, truncated) = result, !truncated else {
            throw EngineError(.signing, .internalFailure, "The local signing tool did not complete.")
        }
        return (status, output)
    }
}
#endif
