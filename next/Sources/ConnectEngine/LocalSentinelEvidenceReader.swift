import ContinuumCore
import Darwin
import Foundation

/// Read the standalone fixture's own evidence, without reaching into other
/// app containers. This is only a self-report and not platform attestation.
public struct LocalSentinelEvidenceReader: LocalFixtureEvidenceReader {
    private let documents: URL
    private let identifier: String
    private let version: String
    private let build: String

    #if os(iOS)
    public init() throws {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let identifier = Bundle.main.bundleIdentifier,
              let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { throw Self.refusal() }
        self.documents = documents
        self.identifier = identifier
        self.version = version
        self.build = build
    }
    #endif

    init(documents: URL, identifier: String, version: String, build: String) {
        self.documents = documents
        self.identifier = identifier
        self.version = version
        self.build = build
    }

    public func read() async throws -> LocalFixtureEvidence {
        guard documents.isFileURL, identifier.hasPrefix(LocalFixtureTrial.originalIdentifier + "."),
              (version == LocalFixtureTrial.bootstrapVersion && build == LocalFixtureTrial.bootstrapBuild) ||
              (version == LocalFixtureTrial.updateVersion && build == LocalFixtureTrial.updateBuild) else { throw Self.refusal() }
        var directory = stat()
        guard lstat(documents.path, &directory) == 0,
              directory.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw Self.refusal() }
        let url = documents.appendingPathComponent("sentinel-evidence.json")
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Self.refusal() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_nlink == 1, info.st_size > 0, info.st_size <= 16_384 else { throw Self.refusal() }
        let bytes = try handle.read(upToCount: 16_385) ?? Data()
        var after = stat()
        guard bytes.count == Int(info.st_size), fstat(fd, &after) == 0,
              after.st_size == info.st_size,
              after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
              let evidence = try? JSONDecoder().decode(LocalFixtureEvidence.self, from: bytes),
              evidence.valid, evidence.identifier == identifier, evidence.version == version,
              evidence.build == build else { throw Self.refusal() }
        return evidence
    }

    private static func refusal() -> EngineError {
        EngineError(.connect, .needsOwner, "Sentinel has not supplied matching local evidence.")
    }
}
