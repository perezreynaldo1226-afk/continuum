#if os(macOS)
import ContainerEngine
import ContinuumCore
import Darwin
import Foundation

/// Generated from the unsigned iPhone artifact at Mac build time. Neither the
/// adjacent manifest nor its digest file is itself a trust root.
public struct BundledPhonePin: Equatable, Sendable {
    public let revision: String
    public let sha256: String
    public let size: Int
    public let identifier: String
    public let version: String
    public let build: String
    public let hostedGroupContract: Bool

    public init(revision: String, sha256: String, size: Int, identifier: String, version: String, build: String, hostedGroupContract: Bool = false) {
        self.revision = revision
        self.sha256 = sha256
        self.size = size
        self.identifier = identifier
        self.version = version
        self.build = build
        self.hostedGroupContract = hostedGroupContract
    }
}

public struct BundledPhoneArtifact: Sendable {
    public let url: URL
    public let pin: BundledPhonePin
    public let digest: PackageDigest

    private struct Manifest: Decodable {
        let commit: String
        let xcode: String
        let identifier: String
        let version: String
        let build: String
        let sha256: String
        let signed: Bool
    }

    /// Read-only verification of the development app's included payload.
    /// The Mac executable must itself be trusted for the compiled pin to be
    /// meaningful. This is not a production publisher signature or install permit.
    public static func verify(resources: URL, expected: BundledPhonePin) throws -> BundledPhoneArtifact {
        let root = resources.appendingPathComponent("PhonePayload", isDirectory: true)
        let manifest = root.appendingPathComponent("build.json")
        let package = root.appendingPathComponent("Continuum-unsigned.ipa")
        var directory = stat()
        guard lstat(root.path, &directory) == 0, directory.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw refusal()
        }
        let manifestSize = try regularSize(manifest, maximum: 16_384)
        let input = try FileHandle(forReadingFrom: manifest)
        defer { try? input.close() }
        let bytes = try input.read(upToCount: 16_385) ?? Data()
        guard bytes.count == manifestSize else { throw refusal() }
        try validateManifest(bytes, expected: expected)
        guard try regularSize(package, maximum: 256 * 1024 * 1024) == expected.size else { throw refusal() }
        let report = try ContainerEngine().inspect(package)
        guard report.digest == PackageDigest(size: expected.size, sha256: expected.sha256),
              report.app.identifier == expected.identifier, report.app.version == expected.version,
              !report.app.signed, !report.app.encrypted,
              report.app.architectures.contains("arm64"),
              case .success? = ContainerEngine().assess(report)[.native] else { throw refusal() }
        return BundledPhoneArtifact(url: package, pin: expected, digest: report.digest)
    }

    static func validateManifest(_ bytes: Data, expected: BundledPhonePin) throws {
        guard bytes.count <= 16_384,
              expected.revision.utf8.count == 40, isHex(expected.revision),
              expected.sha256.utf8.count == 64, isHex(expected.sha256),
              expected.size > 0, expected.size <= 256 * 1024 * 1024,
              expected.identifier == "org.continuum.next",
              !expected.version.isEmpty, !expected.build.isEmpty,
              let manifest = try? JSONDecoder().decode(Manifest.self, from: bytes),
              manifest.commit == expected.revision, manifest.sha256 == expected.sha256,
              manifest.identifier == expected.identifier, manifest.version == expected.version,
              manifest.build == expected.build, !manifest.signed, !manifest.xcode.isEmpty else {
            throw refusal()
        }
    }

    private static func regularSize(_ url: URL, maximum: Int) throws -> Int {
        var item = stat()
        guard lstat(url.path, &item) == 0, item.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              item.st_nlink == 1, item.st_size > 0, item.st_size <= Int64(maximum) else { throw refusal() }
        return Int(item.st_size)
    }

    private static func isHex(_ value: String) -> Bool {
        value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func refusal() -> EngineError {
        EngineError(.container, .invalidPackage, "The included iPhone app does not match this Mac build. Setup is unavailable.")
    }
}
#endif
