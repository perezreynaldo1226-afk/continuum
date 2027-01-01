import CryptoKit
import Darwin
import Foundation
import Security

enum LocalSigningTrialProblem: Error, Equatable, Sendable {
    case invalidPlan, unsupportedOriginal, unsafeTree, toolFailed, wrongEntitlements, tooLarge
}

// An actual local signing operation for an authorized disposable *ad-hoc*
// fixture. No real keychain selector, account, profile issuance, device,
// network timestamp, app launch, or install eligibility. Not registered in UI.
struct LocalSigningTrialResult: Sendable {
    let candidate: Data
    let candidateSHA256: String
    let equivalence: SigningEquivalenceReport
    let staticVerification: StagedCodeCheckReport
    let systemSignerUsed: Bool
    let disposableCertificateMatched: Bool
    let installEligible = false
}

enum LocalSigningTrial {
    // Explicit sentinel: a caller cannot accidentally treat an ad-hoc result
    // as possessing a chosen real signing leaf.
    static let fixtureSigner = String(repeating: "0", count: 64)

    static func sign(original: Data, replacementProfile: Data, entitlements: Data,
                     draft: InstallPlan) throws -> LocalSigningTrialResult {
        try sign(original: original, replacementProfile: replacementProfile, entitlements: entitlements,
                 draft: draft, systemSignerUsed: true, runner: { $0.run() })
    }

    // Injection is for negative fixture tests; any returned result explicitly
    // indicates that the signer was simulated. Verification still uses the
    // real system verifier on the independently reconstructed candidate.
    static func sign(original: Data, replacementProfile: Data, entitlements: Data, draft: InstallPlan,
                     runner: (BoundedProcess) -> ProcessOutcome) throws -> LocalSigningTrialResult {
        try sign(original: original, replacementProfile: replacementProfile, entitlements: entitlements,
                 draft: draft, systemSignerUsed: false, runner: runner)
    }

    private struct DisposableCMS {
        let keychain: URL
        let leaf: Data
        var selector: String { Insecure.SHA1.hash(data: leaf).map { String(format: "%02x", $0) }.joined() }
    }

    // No keychain selector is exposed in the Mac application. This is gated
    // to the actual hosted runner's unique generated fixture certificate.
    static func signHostedCMS(original: Data, replacementProfile: Data, entitlements: Data, draft: InstallPlan,
                              keychain: URL, leaf: Data) throws -> LocalSigningTrialResult {
        let env = ProcessInfo.processInfo.environment
        guard env["GITHUB_ACTIONS"] == "true", env["RUNNER_ENVIRONMENT"] == "github-hosted",
              draft.appIdentifier == DeviceTrialReportCheck.identifier, keychain.isFileURL,
              let temp = env["RUNNER_TEMP"], keychain.path.hasPrefix(temp + "/continuum-cms."),
              keychain.lastPathComponent == "fixture.keychain-db",
              env["CONTINUUM_CI_CMS_KEYCHAIN"] == keychain.path,
              SigningIdentityMatcher.digest(leaf) == draft.signerSHA256,
              let cert = SecCertificateCreateWithData(nil, leaf as CFData) else { throw LocalSigningTrialProblem.invalidPlan }
        var name: CFString?
        guard SecCertificateCopyCommonName(cert, &name) == errSecSuccess,
              let name, (name as String).hasPrefix("Continuum Disposable Code Signing ") else {
            throw LocalSigningTrialProblem.invalidPlan
        }
        return try sign(original: original, replacementProfile: replacementProfile, entitlements: entitlements, draft: draft,
                        systemSignerUsed: true, cms: DisposableCMS(keychain: keychain, leaf: leaf), runner: { $0.run() })
    }

    private static func sign(original: Data, replacementProfile: Data, entitlements: Data, draft: InstallPlan,
                             systemSignerUsed: Bool, cms: DisposableCMS? = nil, runner: (BoundedProcess) -> ProcessOutcome) throws -> LocalSigningTrialResult {
        guard draft.signedSHA256 == nil, draft.signerSHA256 == (cms.map { SigningIdentityMatcher.digest($0.leaf) } ?? fixtureSigner),
              draft.transportBinding == nil, draft.refreshBinding == nil, draft.budget == ResourceBudget(),
              draft.profiles.count == 1, !replacementProfile.isEmpty,
              replacementProfile.count <= SigningRehearsal.largest,
              SigningIdentityMatcher.digest(replacementProfile) == draft.profiles["host"],
              original.count <= SigningRehearsal.largest else { throw LocalSigningTrialProblem.invalidPlan }
        let source = original.withUnsafeBytes { Data($0) }
        let profile = replacementProfile.withUnsafeBytes { Data($0) }
        let requested = entitlements.withUnsafeBytes { Data($0) }
        guard SigningIdentityMatcher.digest(source) == draft.packageSHA256,
              SigningIdentityMatcher.digest(profile) == draft.profiles["host"] else { throw LocalSigningTrialProblem.invalidPlan }
        let requestedPlist = try SigningIdentityMatcher.requested(requested, plan: draft)
        var limits = ZipLimits()
        limits.entries = 1024
        limits.total = UInt64(SigningRehearsal.largest)
        limits.read = SigningRehearsal.largest
        let evidence = try PackageInspection.inspect(data: source, limits: limits)
        guard evidence.app.identifier == draft.appIdentifier, evidence.app.version == draft.version,
              evidence.app.build == draft.build, evidence.extensions.isEmpty, evidence.frameworks == 0,
              StagedCodeCheck.safeComponent(evidence.appName), StagedCodeCheck.safeComponent(evidence.app.executable),
              !["Info.plist", "embedded.mobileprovision", "_CodeSignature"].contains(evidence.app.executable)
        else { throw LocalSigningTrialProblem.unsupportedOriginal }
        let root = "Payload/\(evidence.appName)/"
        let executable = evidence.app.executable
        let archive = try ZipArchive(data: source, limits: limits)
        var input: [String: Data] = [:]
        for entry in archive.entries {
            if entry.isDirectory {
                guard ["Payload/", root, root + "_CodeSignature/"].contains(entry.name) else {
                    throw LocalSigningTrialProblem.unsupportedOriginal
                }
                continue
            }
            guard entry.name.hasPrefix(root) else { throw LocalSigningTrialProblem.unsupportedOriginal }
            let relative = String(entry.name.dropFirst(root.count))
            guard StagedCodeCheck.safeComponent(relative) || relative == "_CodeSignature/CodeResources" else {
                throw LocalSigningTrialProblem.unsupportedOriginal
            }
            let content = try archive.read(entry)
            if ![executable, "embedded.mobileprovision", "_CodeSignature/CodeResources"].contains(relative) {
                guard !StagedCodeCheck.isMachO(content), !relative.lowercased().hasSuffix(".dylib"),
                      !relative.lowercased().hasSuffix(".so") else { throw LocalSigningTrialProblem.unsupportedOriginal }
            }
            input[relative] = content
        }
        guard let program = input[executable], program.u32(0) == 0xFEED_FACF, program.u32(4) == 0x0100_000C,
              let claims = try? CodeSignatureReader.claims(program), claims.kind == .adhoc,
              claims.identifier == draft.appIdentifier, input["_CodeSignature/CodeResources"] != nil
        else { throw LocalSigningTrialProblem.unsupportedOriginal }
        // Reject malformed/unsupported signature layout before invoking a tool.
        _ = try SigningEquivalence.compare(original: program, candidate: program)
        guard let oldProfile = input["embedded.mobileprovision"], !oldProfile.isEmpty else {
            throw LocalSigningTrialProblem.unsupportedOriginal
        }
        var previous = draft
        previous.signedSHA256 = draft.packageSHA256
        previous.profiles = ["host": SigningIdentityMatcher.digest(oldProfile)]
        _ = try StagedCodeCheck.probe(candidate: source, plan: previous)
        input["embedded.mobileprovision"] = profile

        var template = Array(FileManager.default.temporaryDirectory
            .appendingPathComponent("continuum-local-sign.XXXXXX").path.utf8CString)
        guard let path = template.withUnsafeMutableBufferPointer({ buffer -> String? in
            guard let base = buffer.baseAddress, mkdtemp(base) != nil else { return nil }
            return String(cString: base)
        }) else { throw LocalSigningTrialProblem.unsafeTree }
        let workspace = URL(fileURLWithPath: path, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let app = workspace.appendingPathComponent(evidence.appName, isDirectory: true)
        let seal = app.appendingPathComponent("_CodeSignature", isDirectory: true)
        let entitlementFile = workspace.appendingPathComponent("requested.plist")
        try StagedCodeCheck.makeDirectory(app)
        try StagedCodeCheck.makeDirectory(seal)
        for (name, content) in input {
            try StagedCodeCheck.writeNew(content, to: app.appendingPathComponent(name), mode: name == executable ? 0o700 : 0o600)
        }
        try StagedCodeCheck.writeNew(requested, to: entitlementFile, mode: 0o600)
        var arguments = ["--force", "--sign", cms?.selector ?? "-", "--timestamp=none", "--identifier", draft.appIdentifier]
        if let cms { arguments += ["--keychain", cms.keychain.path] }
        arguments += ["--entitlements", entitlementFile.path, app.path]
        let command = BoundedProcess(executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: arguments, timeout: 30, limit: 256 * 1024)
        guard case let .exited(status, _, _, truncated) = runner(command), status == 0, !truncated else {
            throw LocalSigningTrialProblem.toolFailed
        }
        // Neither the signer's exit status nor a matching filename is proof.
        // Snapshot exact bytes of every allowed output; no links/special files,
        // unexpected entries or oversized reads. No output from tools is logged.
        guard try names(workspace) == [evidence.appName, "requested.plist"],
              try names(app) == Set(input.keys.filter { !$0.contains("/") }).union(["_CodeSignature"]),
              try names(seal) == ["CodeResources"],
              try read(entitlementFile, limit: requested.count) == requested else { throw LocalSigningTrialProblem.unsafeTree }
        var output: [String: Data] = [:]
        var remaining = SigningRehearsal.largest
        for (name, expected) in input.sorted(by: { $0.key < $1.key }) {
            let bytes = try read(app.appendingPathComponent(name), limit: remaining)
            remaining -= bytes.count
            if name != executable && name != "_CodeSignature/CodeResources", bytes != expected {
                throw LocalSigningTrialProblem.unsafeTree
            }
            output[root + name] = bytes
        }
        guard let signed = output[root + executable], let actual = try? CodeSignatureReader.claims(signed),
              actual.identifier == draft.appIdentifier, actual.kind == (cms == nil ? .adhoc : .cms),
              let xml = actual.entitlements, let plist = EntitlementPlist.read(xml),
              EntitlementPlist.equal(requestedPlist, plist) else { throw LocalSigningTrialProblem.wrongEntitlements }
        let candidate = try StoredSigningArchive.encode(output, executable: root + executable)
        var plan = draft
        plan.signedSHA256 = SigningIdentityMatcher.digest(candidate)
        let equivalence = try SigningRehearsal.qualifyEquivalence(original: source, candidate: candidate, plan: plan)
        let verification: StagedCodeCheckReport
        if let cms {
            verification = try StagedCodeCheck.probeDisposableCMS(candidate: candidate, plan: plan, requestedEntitlements: requested, leaf: cms.leaf)
        } else {
            verification = try StagedCodeCheck.probe(candidate: candidate, plan: plan)
        }
        return LocalSigningTrialResult(candidate: candidate, candidateSHA256: plan.signedSHA256!,
                                       equivalence: equivalence, staticVerification: verification, systemSignerUsed: systemSignerUsed,
                                       disposableCertificateMatched: cms != nil)
    }

    private static func names(_ url: URL) throws -> Set<String> {
        var info = stat()
        guard Darwin.lstat(url.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              let list = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
            throw LocalSigningTrialProblem.unsafeTree
        }
        return Set(list)
    }

    private static func read(_ url: URL, limit: Int) throws -> Data {
        guard limit >= 0 else { throw LocalSigningTrialProblem.tooLarge }
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw LocalSigningTrialProblem.unsafeTree }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o022 == 0,
              info.st_size >= 0, info.st_size <= Int64(limit) else { throw LocalSigningTrialProblem.unsafeTree }
        var bytes = Data()
        while bytes.count <= limit {
            guard let chunk = try handle.read(upToCount: min(64 * 1024, limit + 1 - bytes.count)), !chunk.isEmpty else { break }
            bytes.append(chunk)
        }
        guard Int64(bytes.count) == info.st_size, bytes.count <= limit else { throw LocalSigningTrialProblem.unsafeTree }
        return bytes
    }
}

// Deterministic stored-only ZIP, limited to previously checked flat fixture
// entries. No links, ZIP64, extra metadata or external archive utility.
private enum StoredSigningArchive {
    static func encode(_ files: [String: Data], executable: String) throws -> Data {
        guard !files.isEmpty, files.count <= 1024, files[executable] != nil else { throw LocalSigningTrialProblem.unsafeTree }
        var out = Data(), directory = Data()
        for (name, content) in files.sorted(by: { $0.key < $1.key }) {
            let path = Data(name.utf8)
            guard !path.isEmpty, path.count <= 512, content.count <= SigningRehearsal.largest - out.count else {
                throw LocalSigningTrialProblem.tooLarge
            }
            let length = UInt32(content.count), crc = CRC32.of(content), offset = UInt32(out.count), n = UInt16(path.count)
            append32(0x04034B50, &out)
            for value in [UInt16(20), 0x0800, 0, 0, 0] { append16(value, &out) }
            for value in [crc, length, length] { append32(value, &out) }
            append16(n, &out); append16(0, &out); out.append(path); out.append(content)
            append32(0x02014B50, &directory)
            for value in [UInt16(0x031E), 20, 0x0800, 0, 0, 0] { append16(value, &directory) }
            for value in [crc, length, length] { append32(value, &directory) }
            append16(n, &directory)
            for _ in 0..<4 { append16(0, &directory) }
            append32((name == executable ? UInt32(0o100700) : UInt32(0o100600)) << 16, &directory)
            append32(offset, &directory); directory.append(path)
            guard out.count + directory.count + 22 <= SigningRehearsal.largest else { throw LocalSigningTrialProblem.tooLarge }
        }
        let start = UInt32(out.count), size = UInt32(directory.count), count = UInt16(files.count)
        out.append(directory)
        append32(0x06054B50, &out)
        for value in [UInt16(0), 0, count, count] { append16(value, &out) }
        append32(size, &out); append32(start, &out); append16(0, &out)
        return out
    }

    private static func append16(_ number: UInt16, _ output: inout Data) {
        withUnsafeBytes(of: number.littleEndian) { output.append(contentsOf: $0) }
    }
    private static func append32(_ number: UInt32, _ output: inout Data) {
        withUnsafeBytes(of: number.littleEndian) { output.append(contentsOf: $0) }
    }
}
