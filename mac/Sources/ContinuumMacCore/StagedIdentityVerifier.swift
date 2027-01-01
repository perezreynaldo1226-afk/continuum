import Darwin
import Foundation
import Security

// Only called inside StagedCodeCheck after system code verification. The system
// displays the leaf certificate and entitlements independently of our parser.
// Apple TN3161 and codesign(1) describe certificate 0 as the signing leaf:
// https://developer.apple.com/documentation/technotes/tn3161-inside-code-signing-certificates
enum StagedIdentityVerifier {
    static func verify(app: URL, program: Data, plan: InstallPlan, requested: Data,
                       runner: (BoundedProcess) -> ProcessOutcome) throws {
        // Single thin arm64 executable only. Do not infer that a check of one
        // architecture authenticates every slice of a universal executable.
        guard program.u32(0) == 0xFEED_FACF, program.u32(4) == 0x0100_000C else {
            throw SigningIdentityProblem.unsupportedExecutable
        }
        guard let claims = try? CodeSignatureReader.claims(program) else {
            throw SigningIdentityProblem.missingSignatureEvidence
        }
        try SigningIdentityMatcher.matchClaims(claims, plan: plan, requested: requested)

        let actual = try display(app: app, runner: runner)
        try SigningIdentityMatcher.matchSystem(display: actual.display, entitlements: actual.entitlements,
                                              leafDER: actual.leaf, plan: plan, requested: requested)
    }

    // A real, non-Apple disposable leaf can prove local CMS and exact
    // entitlement readback, but not Apple team or provisioning authority.
    // Never relax the production identity matcher above to accept it.
    static func verifyDisposableCMS(app: URL, program: Data, plan: InstallPlan, requested: Data, leaf: Data,
                                    runner: (BoundedProcess) -> ProcessOutcome) throws {
        let expected = try SigningIdentityMatcher.requested(requested, plan: plan)
        guard program.u32(0) == 0xFEED_FACF, program.u32(4) == 0x0100_000C,
              let claims = try? CodeSignatureReader.claims(program), claims.kind == .cms, !claims.adhoc,
              claims.identifier == plan.appIdentifier, claims.cdhashes.count == 1,
              let xml = claims.entitlements, let plist = EntitlementPlist.read(xml),
              EntitlementPlist.equal(expected, plist) else { throw SigningIdentityProblem.missingSignatureEvidence }
        let actual = try display(app: app, runner: runner)
        guard actual.leaf == leaf, SigningIdentityMatcher.digest(actual.leaf) == plan.signerSHA256 else {
            throw SigningIdentityProblem.wrongCertificate
        }
        guard let verified = EntitlementPlist.read(actual.entitlements), EntitlementPlist.equal(expected, verified) else {
            throw SigningIdentityProblem.wrongEntitlements
        }
    }

    private static func display(app: URL, runner: (BoundedProcess) -> ProcessOutcome) throws -> (display: Data, entitlements: Data, leaf: Data) {
        var template = Array(FileManager.default.temporaryDirectory
            .appendingPathComponent("continuum-signing-leaf.XXXXXX").path.utf8CString)
        guard let path = template.withUnsafeMutableBufferPointer({ buffer -> String? in
            guard let base = buffer.baseAddress, mkdtemp(base) != nil else { return nil }
            return String(cString: base)
        }) else { throw SigningIdentityProblem.incompleteTool }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let prefix = directory.appendingPathComponent("certificate").path
        let command = BoundedProcess(executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--display", "--verbose=4", "--entitlements", "-", "--xml", "--extract-certificates=" + prefix, app.path],
            timeout: 30, limit: 1024 * 1024)
        guard case let .exited(status, stdout, stderr, truncated) = runner(command), status == 0, !truncated
        else { throw SigningIdentityProblem.incompleteTool }

        // Read only certificate 0, never any chain member as a substitute.
        let leaf = try readLeaf(directory.appendingPathComponent("certificate0"))
        guard SecCertificateCreateWithData(nil, leaf as CFData) != nil else {
            throw SigningIdentityProblem.missingSignatureEvidence
        }
        return (stderr, stdout, leaf)
    }

    private static func readLeaf(_ url: URL) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SigningIdentityProblem.missingSignatureEvidence }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_size > 0, info.st_size <= 1024 * 1024
        else { throw SigningIdentityProblem.missingSignatureEvidence }
        let size = Int(info.st_size)
        var bytes = Data()
        do {
            while bytes.count <= size {
                guard let part = try handle.read(upToCount: min(64 * 1024, size + 1 - bytes.count)), !part.isEmpty else { break }
                bytes.append(part)
            }
        } catch { throw SigningIdentityProblem.incompleteTool }
        guard bytes.count == size else { throw SigningIdentityProblem.missingSignatureEvidence }
        return bytes
    }
}
