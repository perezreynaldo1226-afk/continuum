import CryptoKit
import Darwin
import Foundation

public enum StagedCodeCheckProblem: Error, Equatable, Sendable {
    case invalidPlan
    case wrongCandidate
    case wrongProfile
    case unsupportedLayout
    case stagingFailed
    case stagedBytesChanged
    case localCheckFailed
    case localCheckUnavailable
    case localCheckIncomplete
}

// The result of ONE local verification check. Even a real successful codesign
// exit is not an iOS install decision: profile CMS trust, certificate leaf,
// exact entitlement policy and code equivalence with the original are separate.
public struct StagedCodeCheckReport: Equatable, Sendable {
    public let candidateSHA256: String
    public let planDigest: String
    public let checkedFiles: Int
    public let systemToolUsed: Bool
    public let identityMatched: Bool
    public let installEligible = false
}

public enum StagedCodeCheck {
    // Qualification only: same narrow size/layout as the mock rehearsal.
    // No archive extraction tool, chmod of existing files, app execution,
    // credential access, or device connection. No production caller.
    public static func probe(candidate: Data, plan: InstallPlan) throws -> StagedCodeCheckReport {
        try probe(candidate: candidate, plan: plan, requestedEntitlements: nil, systemToolUsed: true, runner: { $0.run() })
    }

    // Additional identity qualification; not an install verdict. Exact requested
    // entitlement bytes must be bound to the plan before invoking any tool.
    public static func probeIdentity(candidate: Data, plan: InstallPlan, requestedEntitlements: Data) throws -> StagedCodeCheckReport {
        try probe(candidate: candidate, plan: plan, requestedEntitlements: requestedEntitlements,
                  systemToolUsed: true, runner: { $0.run() })
    }

    // Only the disposable hosted-runner certificate fixture calls this.
    // Static signature and exact leaf proof are distinct from Apple identity.
    static func probeDisposableCMS(candidate: Data, plan: InstallPlan, requestedEntitlements: Data, leaf: Data) throws -> StagedCodeCheckReport {
        try probe(candidate: candidate, plan: plan, requestedEntitlements: requestedEntitlements, fixtureLeaf: leaf,
                  systemToolUsed: true, runner: { $0.run() })
    }

    // Internal injection for adversarial tests. An injected success is labelled
    // simulated, not evidence that Apple's verifier ran.
    static func probe(candidate: Data, plan: InstallPlan,
                      runner: (BoundedProcess) -> ProcessOutcome) throws -> StagedCodeCheckReport {
        try probe(candidate: candidate, plan: plan, requestedEntitlements: nil, systemToolUsed: false, runner: runner)
    }

    private static func probe(candidate: Data, plan: InstallPlan, requestedEntitlements: Data?, fixtureLeaf: Data? = nil, systemToolUsed: Bool,
                              runner: (BoundedProcess) -> ProcessOutcome) throws -> StagedCodeCheckReport {
        guard let expected = plan.signedSHA256, validDigest(expected), validDigest(plan.packageSHA256),
              validDigest(plan.signerSHA256), plan.profiles.count == 1,
              let profile = plan.profiles["host"], validDigest(profile), !plan.device.isEmpty
        else { throw StagedCodeCheckProblem.invalidPlan }
        if let requestedEntitlements { _ = try SigningIdentityMatcher.requested(requestedEntitlements, plan: plan) }
        guard candidate.count <= SigningRehearsal.largest else { throw StagedCodeCheckProblem.unsupportedLayout }
        let bytes = candidate.withUnsafeBytes { Data($0) }
        guard digest(bytes) == expected else { throw StagedCodeCheckProblem.wrongCandidate }

        var limits = ZipLimits()
        limits.entries = 1024
        limits.read = SigningRehearsal.largest
        limits.total = UInt64(SigningRehearsal.largest)
        let evidence = try PackageInspection.inspect(data: bytes, limits: limits)
        guard evidence.app.identifier == plan.appIdentifier,
              evidence.app.version == plan.version, evidence.app.build == plan.build
        else { throw StagedCodeCheckProblem.wrongCandidate }
        guard evidence.extensions.isEmpty, evidence.frameworks == 0,
              safeComponent(evidence.appName), safeComponent(evidence.app.executable),
              !["Info.plist", "embedded.mobileprovision", "_CodeSignature"].contains(evidence.app.executable)
        else { throw StagedCodeCheckProblem.unsupportedLayout }

        let root = "Payload/\(evidence.appName)/"
        let archive = try ZipArchive(data: bytes, limits: limits)
        var expectedFiles: [String: Data] = [:]
        for entry in archive.entries {
            if entry.isDirectory {
                guard ["Payload/", root, root + "_CodeSignature/"].contains(entry.name) else {
                    throw StagedCodeCheckProblem.unsupportedLayout
                }
                continue
            }
            guard entry.name.hasPrefix(root) else { throw StagedCodeCheckProblem.unsupportedLayout }
            let relative = String(entry.name.dropFirst(root.count))
            guard relative == "_CodeSignature/CodeResources" || safeComponent(relative) else {
                throw StagedCodeCheckProblem.unsupportedLayout
            }
            let contents = try archive.read(entry)
            if ![evidence.app.executable, "embedded.mobileprovision", "_CodeSignature/CodeResources"].contains(relative) {
                guard !relative.lowercased().hasSuffix(".dylib"), !relative.lowercased().hasSuffix(".so"),
                      !isMachO(contents) else { throw StagedCodeCheckProblem.unsupportedLayout }
            }
            expectedFiles[relative] = contents
        }
        guard let embedded = expectedFiles["embedded.mobileprovision"], !embedded.isEmpty,
              digest(embedded) == profile else { throw StagedCodeCheckProblem.wrongProfile }
        guard let sealed = expectedFiles["_CodeSignature/CodeResources"], !sealed.isEmpty,
              expectedFiles["_CodeSignature"] == nil else { throw StagedCodeCheckProblem.unsupportedLayout }

        // mkdtemp atomically reserves a private 0700 directory. No names from
        // the archive are used outside it. Writes are exclusive and no-follow.
        var template = Array(FileManager.default.temporaryDirectory
            .appendingPathComponent("continuum-code-check.XXXXXX").path.utf8CString)
        guard let path = template.withUnsafeMutableBufferPointer({ buffer -> String? in
            guard let base = buffer.baseAddress, mkdtemp(base) != nil else { return nil }
            return String(cString: base)
        }) else { throw StagedCodeCheckProblem.stagingFailed }
        let workspace = URL(fileURLWithPath: path, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let app = workspace.appendingPathComponent(evidence.appName, isDirectory: true)
        let sealDirectory = app.appendingPathComponent("_CodeSignature", isDirectory: true)
        try makeDirectory(app)
        try makeDirectory(sealDirectory)
        for (relative, content) in expectedFiles {
            let url = app.appendingPathComponent(relative)
            try writeNew(content, to: url, mode: relative == evidence.app.executable ? 0o700 : 0o600)
        }
        try compareTree(workspace, app: app, expected: expectedFiles, executable: evidence.app.executable)

        // Fixed executable/arguments, bounded runtime and output, no shell.
        // Never use --deep as a substitute for independently checking each
        // nested role. Nested code is not supported by this probe.
        let command = BoundedProcess(executable: URL(fileURLWithPath: "/usr/bin/codesign"),
                                     arguments: ["--verify", "--strict", "--all-architectures", "--verbose=2", app.path],
                                     timeout: 30, limit: 256 * 1024)
        switch runner(command) {
        case let .exited(status, _, _, truncated):
            guard !truncated else { throw StagedCodeCheckProblem.localCheckIncomplete }
            guard status == 0 else { throw StagedCodeCheckProblem.localCheckFailed }
        case .couldNotStart: throw StagedCodeCheckProblem.localCheckUnavailable
        case .timedOut, .signaled, .outputIncomplete: throw StagedCodeCheckProblem.localCheckIncomplete
        }

        try compareTree(workspace, app: app, expected: expectedFiles, executable: evidence.app.executable)
        if let requestedEntitlements {
            guard let program = expectedFiles[evidence.app.executable] else { throw SigningIdentityProblem.unsupportedExecutable }
            if let fixtureLeaf {
                try StagedIdentityVerifier.verifyDisposableCMS(app: app, program: program, plan: plan, requested: requestedEntitlements, leaf: fixtureLeaf, runner: runner)
            } else {
                try StagedIdentityVerifier.verify(app: app, program: program, plan: plan, requested: requestedEntitlements, runner: runner)
            }
        }

        // Fail if the verifier (or a concurrent change) changed any byte,
        // permission, link count or entry set. This protects against ordinary
        // changes; the private directory is NOT a sandbox from the same UID.
        try compareTree(workspace, app: app, expected: expectedFiles, executable: evidence.app.executable)
        return StagedCodeCheckReport(candidateSHA256: expected, planDigest: plan.digest,
                                     checkedFiles: expectedFiles.count, systemToolUsed: systemToolUsed,
                                     identityMatched: requestedEntitlements != nil && fixtureLeaf == nil)
    }

    static func makeDirectory(_ url: URL) throws {
        guard Darwin.mkdir(url.path, 0o700) == 0 else { throw StagedCodeCheckProblem.stagingFailed }
    }

    static func writeNew(_ bytes: Data, to url: URL, mode: mode_t) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { throw StagedCodeCheckProblem.stagingFailed }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard fchmod(fd, mode) == 0 else { throw StagedCodeCheckProblem.stagingFailed }
        do { try handle.write(contentsOf: bytes) }
        catch { throw StagedCodeCheckProblem.stagingFailed }
    }

    private static func names(_ url: URL) throws -> Set<String> {
        var info = stat()
        guard Darwin.lstat(url.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700,
              let list = try? FileManager.default.contentsOfDirectory(atPath: url.path)
        else { throw StagedCodeCheckProblem.stagedBytesChanged }
        return Set(list)
    }

    private static func compareTree(_ workspace: URL, app: URL, expected: [String: Data], executable: String) throws {
        guard try names(workspace) == [app.lastPathComponent],
              try names(app) == Set(expected.keys.filter { !$0.contains("/") }).union(["_CodeSignature"]),
              try names(app.appendingPathComponent("_CodeSignature")) == ["CodeResources"]
        else { throw StagedCodeCheckProblem.stagedBytesChanged }
        for (name, bytes) in expected {
            let url = app.appendingPathComponent(name)
            // O_NONBLOCK avoids a hang on a substituted special file.
            let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw StagedCodeCheckProblem.stagedBytesChanged }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            let mode: mode_t = name == executable ? 0o700 : 0o600
            guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_mode & 0o777 == mode, info.st_uid == geteuid(), info.st_nlink == 1,
                  info.st_size == Int64(bytes.count)
            else { throw StagedCodeCheckProblem.stagedBytesChanged }
            var readback = Data()
            do {
                while readback.count <= bytes.count {
                    guard let chunk = try handle.read(upToCount: min(64 * 1024, bytes.count + 1 - readback.count)),
                          !chunk.isEmpty else { break }
                    readback.append(chunk)
                }
            } catch { throw StagedCodeCheckProblem.stagedBytesChanged }
            guard readback == bytes else { throw StagedCodeCheckProblem.stagedBytesChanged }
        }
    }

    static func safeComponent(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && name.utf8.count <= 128 &&
        name.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    static func isMachO(_ bytes: Data) -> Bool {
        let magic = Array(bytes.prefix(4))
        let magics: [[UInt8]] = [[0xCF, 0xFA, 0xED, 0xFE], [0xCE, 0xFA, 0xED, 0xFE],
                [0xFE, 0xED, 0xFA, 0xCF], [0xFE, 0xED, 0xFA, 0xCE],
                [0xCA, 0xFE, 0xBA, 0xBE], [0xCA, 0xFE, 0xBA, 0xBF],
                [0xBE, 0xBA, 0xFE, 0xCA], [0xBF, 0xBA, 0xFE, 0xCA]]
        return magics.contains(magic)
    }

    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}
