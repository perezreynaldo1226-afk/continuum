import Foundation
import CryptoKit
import Darwin

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw NSError(domain: "ReposTweaksTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

private func expectThrows<T>(_ message: String, _ body: () throws -> T) throws {
    do {
        _ = try body()
    } catch {
        return
    }
    throw NSError(domain: "ReposTweaksTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Expected throw: \(message)"])
}

private func appendU32LE(_ data: inout Data, _ v: UInt32) {
    var x = v.littleEndian
    withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
}

private func appendU64LE(_ data: inout Data, _ v: UInt64) {
    var x = v.littleEndian
    withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
}

private func appendU32BE(_ data: inout Data, _ v: UInt32) {
    var x = v.bigEndian
    withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
}

/// Builds a structurally valid minimal little-endian arm64 Mach-O with one
/// LC_SEGMENT_64 (__TEXT) + one section_64 (__text) and exact `paddingBytes`
/// between the end of load commands and the start of section data.
private func makeMinimalArm64MachO(paddingBytes: Int = 72) -> Data {
    let headerSize: UInt32 = 32
    let segCmdSize: UInt32 = 72 + 80 // segment_command_64 + 1 section_64
    let textOffset: UInt32 = headerSize + segCmdSize + UInt32(paddingBytes)
    let textSize: UInt64 = 16

    var out = Data()
    // mach_header_64 (32 bytes)
    appendU32LE(&out, 0xFEED_FACF) // MH_MAGIC_64
    appendU32LE(&out, 0x0100_000C) // CPU_TYPE_ARM64
    appendU32LE(&out, 0)           // cpusubtype
    appendU32LE(&out, 6)           // MH_DYLIB
    appendU32LE(&out, 1)           // ncmds
    appendU32LE(&out, segCmdSize)  // sizeofcmds
    appendU32LE(&out, 0)           // flags
    appendU32LE(&out, 0)           // reserved

    // LC_SEGMENT_64 (72 bytes)
    appendU32LE(&out, 0x19)        // LC_SEGMENT_64
    appendU32LE(&out, segCmdSize)
    var segName = Data("__TEXT".utf8)
    segName.append(Data(repeating: 0, count: 16 - segName.count))
    out.append(segName)
    appendU64LE(&out, 0)           // vmaddr
    appendU64LE(&out, 0x4000)      // vmsize
    appendU64LE(&out, 0)           // fileoff
    appendU64LE(&out, UInt64(textOffset) + textSize) // filesize
    appendU32LE(&out, 5)           // maxprot
    appendU32LE(&out, 5)           // initprot
    appendU32LE(&out, 1)           // nsects
    appendU32LE(&out, 0)           // flags

    // section_64 (80 bytes)
    var sectName = Data("__text".utf8)
    sectName.append(Data(repeating: 0, count: 16 - sectName.count))
    out.append(sectName)
    out.append(segName)
    appendU64LE(&out, 0)           // addr
    appendU64LE(&out, textSize)    // size
    appendU32LE(&out, textOffset)  // offset
    appendU32LE(&out, 2)           // align
    appendU32LE(&out, 0)           // reloff
    appendU32LE(&out, 0)           // nreloc
    appendU32LE(&out, 0)           // flags (non-zerofill)
    appendU32LE(&out, 0)           // reserved1
    appendU32LE(&out, 0)           // reserved2
    appendU32LE(&out, 0)           // reserved3

    out.append(Data(repeating: 0, count: paddingBytes))
    out.append(Data(repeating: 0x1F, count: Int(textSize)))
    return out
}

private func makeFatMachO(slices: [(cputype: UInt32, data: Data, overlapPrevious: Bool)]) -> Data {
    var out = Data()
    appendU32BE(&out, 0xCAFE_BABE) // FAT_MAGIC (big-endian on disk)
    appendU32BE(&out, UInt32(slices.count))
    let tableEnd = UInt32(8 + slices.count * 20)
    var cursor = tableEnd
    var offsets: [UInt32] = []
    for s in slices {
        let off = s.overlapPrevious && !offsets.isEmpty ? offsets.last! : cursor
        offsets.append(off)
        cursor = max(cursor, off + UInt32(s.data.count))
    }
    for (i, s) in slices.enumerated() {
        appendU32BE(&out, s.cputype)
        appendU32BE(&out, 0)
        appendU32BE(&out, offsets[i])
        appendU32BE(&out, UInt32(s.data.count))
        appendU32BE(&out, 0)
    }
    for (i, s) in slices.enumerated() {
        if out.count < Int(offsets[i]) {
            out.append(Data(repeating: 0, count: Int(offsets[i]) - out.count))
        }
        if !s.overlapPrevious {
            out.append(s.data)
        }
    }
    return out
}

@main
struct ReposTweaksTests {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try testURLValidation()
        try testSHA256AndPackageValidation(root: root)
        try testCatalogDecoding()
        try testSafeFileIOAndCache(root: root)
        try testRefreshTrackerAndSameDataFix()
        try testDownloadStateAndSyncCloser()
        try testRepositoryImportContract(root: root)
        try testTweakCompatibility(root: root)
        print("ReposTweaksTests passed (8 suites).")
    }

    static func testURLValidation() throws {
        let u1 = try ReposURLValidator.normalizeSourceURL(from: "  HTTPS://EXAMPLE.COM:443/source.json#frag  ")
        try require(u1.absoluteString == "https://example.com/source.json", "normalize HTTPS URL: \(u1)")
        let u2 = try ReposURLValidator.normalizeSourceURL(from: "example.com/alt.json")
        try require(u2.absoluteString == "https://example.com/alt.json", "bare host defaults to HTTPS")
        let u3 = try ReposURLValidator.normalizeSourceURL(from: "example.com:8443/source.json")
        try require(u3.absoluteString == "https://example.com:8443/source.json", "bare host:port defaults to HTTPS")

        try expectThrows("http rejected") { try ReposURLValidator.normalizeSourceURL(from: "http://example.com/source.json") }
        try expectThrows("file rejected") { try ReposURLValidator.normalizeSourceURL(from: "file:///etc/passwd") }
        try expectThrows("local path rejected") { try ReposURLValidator.normalizeSourceURL(from: "/var/mobile/source.json") }
        try expectThrows("javascript rejected") { try ReposURLValidator.normalizeSourceURL(from: "javascript:alert(1)") }
        try expectThrows("credentials rejected") { try ReposURLValidator.normalizeSourceURL(from: "https://user:pass@example.com/s.json") }
        try expectThrows("control chars rejected") { try ReposURLValidator.normalizeSourceURL(from: "https://example.com/\nfoo") }
        try expectThrows("empty rejected") { try ReposURLValidator.normalizeSourceURL(from: "   ") }

        let okRedirect = try ReposURLValidator.validateRedirectURL(to: URL(string: "https://cdn.example.com/s.json")!, redirectCount: 4)
        try require(okRedirect.scheme == "https", "redirect within limit allowed")
        try expectThrows("too many redirects") {
            try ReposURLValidator.validateRedirectURL(to: URL(string: "https://cdn.example.com/s.json")!, redirectCount: ReposPolicy.maxRedirects)
        }
        try expectThrows("http downgrade redirect") {
            try ReposURLValidator.validateRedirectURL(to: URL(string: "http://cdn.example.com/s.json")!, redirectCount: 0)
        }

        let k1 = ReposURLValidator.canonicalSourceKey(URL(string: "https://Example.COM:443/repo/")!)
        let k2 = ReposURLValidator.canonicalSourceKey(URL(string: "https://example.com/repo#top")!)
        try require(k1 == k2, "canonical source keys match")

        if case .incompatible(let raw, let reason) = ReposURLValidator.classifyStoredSourceURL("http://legacy.example.com/s.json") {
            try require(raw == "http://legacy.example.com/s.json" && !reason.isEmpty, "legacy http preserved with reason")
        } else {
            throw NSError(domain: "ReposTweaksTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "expected incompatible classification"])
        }
        if case .compatible(let compat) = ReposURLValidator.classifyStoredSourceURL("https://ok.example.com/s.json") {
            try require(compat.scheme == "https", "valid stored HTTPS URL stays compatible")
        } else {
            throw NSError(domain: "ReposTweaksTests", code: 4, userInfo: [NSLocalizedDescriptionKey: "expected compatible classification"])
        }
    }

    static func testSHA256AndPackageValidation(root: URL) throws {
        let validUpper = String(repeating: "A", count: 64)
        try require(ReposSHA256.classify(nil) == .absent, "nil hash is absent")
        try require(ReposSHA256.classify(validUpper) == .valid(validUpper.lowercased()), "64 hex normalized")
        try require({ if case .invalid = ReposSHA256.classify("") { return true }; return false }(), "empty string hash is invalid")
        try require({ if case .invalid = ReposSHA256.classify("abc123") { return true }; return false }(), "short hash is invalid")
        try require({ if case .invalid = ReposSHA256.classify("sha256:" + validUpper) { return true }; return false }(), "prefixed hash is invalid")
        try require({ if case .invalid = ReposSHA256.classify(String(repeating: "z", count: 64)) { return true }; return false }(), "non-hex hash is invalid")

        try require(try ReposPackageCheck.resolvePackageExtension(for: URL(string: "https://e.com/app.ipa?t=1")!) == "ipa", "ipa ext")
        try require(try ReposPackageCheck.resolvePackageExtension(for: URL(string: "https://e.com/app.TIPA")!) == "tipa", "tipa ext")
        try require(try ReposPackageCheck.resolvePackageExtension(for: URL(string: "https://e.com/download?id=9")!) == "ipa", "no ext defaults ipa")
        try expectThrows("deb rejected") { try ReposPackageCheck.resolvePackageExtension(for: URL(string: "https://e.com/tweak.deb")!) }
        try expectThrows("zip rejected") { try ReposPackageCheck.resolvePackageExtension(for: URL(string: "https://e.com/archive.zip")!) }

        let dir = root.appendingPathComponent("pkg-check", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let zipData = Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00])
        let zipDigest = ReposSHA256.hexDigest(of: zipData)
        let ipaURL = dir.appendingPathComponent("good.ipa")
        try zipData.write(to: ipaURL)

        let verified = try ReposPackageCheck.validateDownloadedPackage(
            at: ipaURL, declaredHash: .valid(zipDigest), actualBytes: Int64(zipData.count), actualSHA256: zipDigest
        )
        try require(verified.isVerified && verified.isAllowedToImport, "matching hash verified")

        let unverified = try ReposPackageCheck.validateDownloadedPackage(
            at: ipaURL, declaredHash: .absent, actualBytes: Int64(zipData.count), actualSHA256: zipDigest
        )
        try require(!unverified.isVerified && unverified.isAllowedToImport && unverified.label == "unverified_no_hash", "absent hash explicitly unverified")

        try expectThrows("hash mismatch fails") {
            try ReposPackageCheck.validateDownloadedPackage(
                at: ipaURL, declaredHash: .valid(String(repeating: "0", count: 64)), actualBytes: Int64(zipData.count), actualSHA256: zipDigest
            )
        }
        try expectThrows("malformed declared hash fails") {
            try ReposPackageCheck.validateDownloadedPackage(
                at: ipaURL, declaredHash: .invalid("bad"), actualBytes: Int64(zipData.count), actualSHA256: zipDigest
            )
        }

        let badMagicURL = dir.appendingPathComponent("fake.ipa")
        let badData = Data("not a zip".utf8)
        try badData.write(to: badMagicURL)
        try expectThrows("bad zip magic fails") {
            try ReposPackageCheck.validateDownloadedPackage(
                at: badMagicURL, declaredHash: .absent, actualBytes: Int64(badData.count), actualSHA256: ReposSHA256.hexDigest(of: badData)
            )
        }
    }

    static func testCatalogDecoding() throws {
        let baseURL = URL(string: "https://repo.example.com/source.json")!
        let digest = String(repeating: "a", count: 64)
        let catalogJSON = """
        {
          "version": 2,
          "name": "Example Repo",
          "subtitle": "Test feed",
          "website": "https://repo.example.com",
          "apps": [
            {
              "name": "ModernApp",
              "bundleIdentifier": "com.example.modern",
              "developerName": "Dev",
              "localizedDescription": "Full app description",
              "iconURL": "https://repo.example.com/icon.png",
              "screenshots": {
                "iphone": [
                  { "imageURL": "https://repo.example.com/s1.png", "width": 1170, "height": 2532 },
                  "http://insecure.example.com/skip.png",
                  "https://repo.example.com/s2.png"
                ],
                "ipad": ["https://repo.example.com/ipad1.png"]
              },
              "releaseChannels": [
                {
                  "track": "stable",
                  "releases": [
                    {
                      "version": "2.0",
                      "buildVersion": "200",
                      "date": "2026-12-01T10:00:00Z",
                      "localizedDescription": "Changelog 2.0",
                      "downloadURL": "https://cdn.example.com/modern-2.0.ipa",
                      "size": 123456,
                      "sha256": "\(digest)",
                      "minOSVersion": "15.0"
                    },
                    {
                      "version": "1.9",
                      "buildNumber": "190",
                      "date": "2026-11-15",
                      "downloadURL": "http://insecure.example.com/old.ipa"
                    }
                  ]
                }
              ]
            },
            {
              "name": "LegacyApp",
              "bundleIdentifier": "com.example.legacy",
              "version": "1.0",
              "versionDate": "2025-05-01",
              "versionDescription": "Initial release",
              "downloadURL": "apps/legacy-1.0.ipa",
              "screenshotURLs": ["https://repo.example.com/leg1.png"]
            },
            {
              "name": "BuildNumberV1App",
              "bundleIdentifier": "com.example.v1",
              "versions": [
                {
                  "version": "1.2",
                  "buildNumber": "12",
                  "date": "2026-01-01",
                  "downloadURL": "https://cdn.example.com/v1.ipa",
                  "sha256": "invalid"
                }
              ]
            }
          ]
        }
        """
        let data = Data(catalogJSON.utf8)
        let first = try ReposCatalogDecoder.decode(from: data, baseURL: baseURL)
        let second = try ReposCatalogDecoder.decode(from: data, baseURL: baseURL)
        try require(first.formatVersion == 2 && first.apps.count == 3, "decoded 3 apps in v2 catalog")
        try require(first.apps.map(\.id) == second.apps.map(\.id), "deterministic app IDs")

        let modern = first.apps[0]
        try require(modern.screenshots.count == 3, "kept 3 HTTPS screenshots, dropped HTTP")
        try require(modern.versions.count == 1 && modern.skippedVersionCount == 1, "kept HTTPS release, skipped HTTP release")
        try require(modern.versions[0].track == "stable" && modern.versions[0].buildVersion == "200", "track and buildVersion decoded")
        try require(modern.versions[0].osRequirementText == "iOS 15.0+", "OS requirement decoded")
        try require(modern.versions[0].declaredSHA256 == .valid(digest), "SHA-256 decoded")

        let legacy = first.apps[1]
        try require(legacy.latestVersion?.downloadURL.absoluteString == "https://repo.example.com/apps/legacy-1.0.ipa", "relative HTTPS resolved")
        try require(legacy.screenshots.count == 1, "legacy screenshotURLs decoded")
        try require(legacy.latestVersion?.osRequirementText == nil, "absent OS requirement stays nil")

        let v1 = first.apps[2]
        try require(v1.latestVersion?.buildVersion == "12", "legacy buildNumber decoded")
        if case .invalid = v1.latestVersion?.declaredSHA256 { }
        else { throw NSError(domain: "ReposTweaksTests", code: 5, userInfo: [NSLocalizedDescriptionKey: "malformed sha256 preserved as invalid"]) }

        try expectThrows("missing name rejected") {
            try ReposCatalogDecoder.decode(from: Data("{\"apps\":[]}".utf8), baseURL: baseURL)
        }
        try expectThrows("oversized catalog rejected") {
            try ReposCatalogDecoder.decode(from: Data(repeating: 0x20, count: ReposPolicy.maxSourceBytes + 1), baseURL: baseURL)
        }
    }

    static func testSafeFileIOAndCache(root: URL) throws {
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        let store = ReposCacheStore(directory: cacheDir)
        let url = URL(string: "https://repo.example.com/s.json")!
        let payload = Data("{\"name\":\"Cached\"}".utf8)
        try store.save(payload, for: url)
        try require(try store.load(for: url) == payload, "cache round trip")

        let expectedHash = ReposSHA256.hexDigest(of: Data(url.absoluteString.utf8))
        try require(ReposCacheStore.fileName(for: url) == "\(expectedHash).json", "cache filename matches upstream scheme")

        let secret = root.appendingPathComponent("secret.txt")
        try Data("SECRET".utf8).write(to: secret)
        let target = store.fileURL(for: url)
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: secret)
        try expectThrows("symlink cache load refused") { try store.load(for: url) }
        try expectThrows("symlink cache save refused") { try store.save(payload, for: url) }
        try expectThrows("symlink cache remove refused") { try store.remove(for: url) }

        let attemptsRoot = root.appendingPathComponent("attempts", isDirectory: true)
        let emptyDir = try ReposSafeFileIO.createAttemptDirectory(under: attemptsRoot)
        let freshDir = try ReposSafeFileIO.createAttemptDirectory(under: attemptsRoot)
        try Data("keep".utf8).write(to: freshDir.appendingPathComponent("package.ipa"))
        ReposSafeFileIO.sweepStaleAttempts(under: attemptsRoot, maxAgeSeconds: 3600)
        try require(!FileManager.default.fileExists(atPath: emptyDir.path), "empty attempt swept")
        try require(FileManager.default.fileExists(atPath: freshDir.path), "fresh non-empty attempt preserved")
        ReposSafeFileIO.sweepStaleAttempts(under: attemptsRoot, maxAgeSeconds: 0)
        try require(!FileManager.default.fileExists(atPath: freshDir.path), "stale attempt swept")
    }

    static func testRefreshTrackerAndSameDataFix() throws {
        var tracker = ReposRefreshTracker()
        let id = "https://repo.example.com/s.json"
        let t1 = tracker.begin(for: id)
        let t2 = tracker.begin(for: id)
        try require(!tracker.isCurrent(id: id, token: t1), "older token superseded")
        try require(tracker.isCurrent(id: id, token: t2), "newer token current")
        tracker.cancel(for: id)
        try require(!tracker.isCurrent(id: id, token: t2), "cancelled source rejects completion")
    }

    static func testDownloadStateAndSyncCloser() throws {
        // cancel-A / start-B / late A progress & finish / cancel-B
        var state = ReposDownloadState()
        guard let tokenA = state.begin(versionID: "verA") else {
            throw NSError(domain: "ReposTweaksTests", code: 10, userInfo: [NSLocalizedDescriptionKey: "begin A failed"])
        }
        try require(state.begin(versionID: "verDup") == nil, "concurrent start blocked")
        try require(state.cancelActive() == tokenA, "cancel A returns A token")
        try require(!state.isDownloading && !state.isCurrent(tokenA), "A inactive after cancel")

        guard let tokenB = state.begin(versionID: "verB") else {
            throw NSError(domain: "ReposTweaksTests", code: 11, userInfo: [NSLocalizedDescriptionKey: "begin B failed"])
        }
        try require(!state.updateProgress(token: tokenA, text: "stale A"), "late A progress ignored")
        try require(state.statusText == "Downloading…", "B status untouched by late A progress")
        try require(!state.finish(token: tokenA), "late A finish ignored")
        try require(state.isDownloading && state.activeVersionID == "verB" && state.isCurrent(tokenB), "B unaffected by late A finish")
        try require(state.updateProgress(token: tokenB, text: "50%"), "B progress accepted")
        try require(state.statusText == "50%", "B status updated")
        try require(state.cancelActive() == tokenB, "cancel B clears B")
        try require(!state.isDownloading && !state.finish(token: tokenB), "late B finish ignored after cancel")

        // Injected fsync failure: close called exactly once, errno preserved, fd cleared to -1.
        var fd: Int32 = 42
        var closeCalls = 0
        var capturedError: Error?
        do {
            try ReposSyncCloser.syncAndClose(
                fd: &fd,
                sync: { _ in -1 },
                closeFD: { passed in closeCalls += 1; return passed == 42 ? 0 : -1 },
                getErrno: { EIO }
            )
        } catch {
            capturedError = error
        }
        try require(fd == -1, "fd cleared after failed sync")
        try require(closeCalls == 1, "close called exactly once on failed sync (got \(closeCalls))")
        try require((capturedError?.localizedDescription ?? "").contains("errno \(EIO)"), "errno preserved on failed sync")

        // Calling syncAndClose again is a no-op (no double close).
        try ReposSyncCloser.syncAndClose(fd: &fd, sync: { _ in 0 }, closeFD: { _ in closeCalls += 1; return 0 })
        try require(closeCalls == 1, "second syncAndClose does not close again")

        // Success path closes exactly once.
        var fd2: Int32 = 7
        var closeCalls2 = 0
        try ReposSyncCloser.syncAndClose(fd: &fd2, sync: { _ in 0 }, closeFD: { _ in closeCalls2 += 1; return 0 })
        try require(fd2 == -1 && closeCalls2 == 1, "success sync closes exactly once")
    }

    static func testRepositoryImportContract(root: URL) throws {
        let attemptsRoot = root.appendingPathComponent("handoff-attempts", isDirectory: true)
        let attemptDir = try ReposSafeFileIO.createAttemptDirectory(under: attemptsRoot)
        let staged = attemptDir.appendingPathComponent("package.ipa")
        let bytes = Data([0x50, 0x4B, 0x03, 0x04]) + Data(repeating: 0x42, count: 64)
        let digest = ReposSHA256.hexDigest(of: bytes)
        try bytes.write(to: staged)
        _ = try ReposPackageCheck.validateDownloadedPackage(at: staged, declaredHash: .valid(digest), actualBytes: Int64(bytes.count), actualSHA256: digest)

        let claimRoot = root.appendingPathComponent("claim-root", isDirectory: true)
        let pkg = LCRepositoryPackage(file: staged, sha256: digest)
        let claimed = try pkg.claim(in: claimRoot)
        defer { try? FileManager.default.removeItem(at: claimed) }
        try require(try Data(contentsOf: claimed) == bytes, "claimed bytes match downloaded bytes")
        try require(!FileManager.default.fileExists(atPath: staged.path), "original file moved away by claim")
    }

    static func testTweakCompatibility(root: URL) throws {
        let dir = root.appendingPathComponent("tweaks", isDirectory: true)
        let dest = root.appendingPathComponent("tweaks-dest", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        // Genuine minimal structurally valid arm64 Mach-O with 72 bytes of rpath padding.
        let validMachO = makeMinimalArm64MachO(paddingBytes: 72)
        let goodDylib = dir.appendingPathComponent("Good.dylib")
        try validMachO.write(to: goodDylib)
        try require(LCTweakCompatibility.inspectItem(at: goodDylib) == .supportedDylib, "valid minimal arm64 Mach-O accepted")

        // Patch failure keeps destination clean (never published!).
        var patchedPath: String?
        try expectThrows("patch failure aborts publish") {
            try LCTweakCompatibility.stageAndInstallTweak(from: goodDylib, into: dest) { url in
                patchedPath = url.path
                return "simulated LCParseMachO error"
            }
        }
        try require(patchedPath?.contains(".continuum-stage-") == true, "patching ran inside staging")
        try require(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("Good.dylib").path), "failed patch did not publish")

        // Successful patch publishes cleanly.
        let dylibRes = try LCTweakCompatibility.stageAndInstallTweak(from: goodDylib, into: dest) { _ in nil }
        try require(!dylibRes.isFolder && !dylibRes.isFramework && dylibRes.isTweak, "dylib install metadata")
        try expectThrows("duplicate destination refused") {
            try LCTweakCompatibility.stageAndInstallTweak(from: goodDylib, into: dest)
        }

        // Insufficient padding (< 72 bytes) rejected.
        let tightDylib = dir.appendingPathComponent("Tight.dylib")
        try makeMinimalArm64MachO(paddingBytes: 40).write(to: tightDylib)
        if case .invalidDylib(let reason) = LCTweakCompatibility.inspectItem(at: tightDylib) {
            try require(reason.contains("padding"), "tight padding reason: \(reason)")
        } else { throw NSError(domain: "ReposTweaksTests", code: 6, userInfo: [NSLocalizedDescriptionKey: "insufficient padding rejected"]) }

        // Truncated 8-byte magic-only header rejected.
        let truncDylib = dir.appendingPathComponent("Trunc.dylib")
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01]).write(to: truncDylib)
        if case .invalidDylib = LCTweakCompatibility.inspectItem(at: truncDylib) { }
        else { throw NSError(domain: "ReposTweaksTests", code: 7, userInfo: [NSLocalizedDescriptionKey: "truncated Mach-O rejected"]) }

        // 32-bit MH_MAGIC rejected.
        var magic32 = Data()
        appendU32LE(&magic32, 0xFEED_FACE)
        magic32.append(Data(repeating: 0, count: 64))
        let dylib32 = dir.appendingPathComponent("Arch32.dylib")
        try magic32.write(to: dylib32)
        if case .invalidDylib = LCTweakCompatibility.inspectItem(at: dylib32) { }
        else { throw NSError(domain: "ReposTweaksTests", code: 8, userInfo: [NSLocalizedDescriptionKey: "32-bit Mach-O rejected"]) }

        // Overflowing cmdsize rejected.
        var badCmd = makeMinimalArm64MachO(paddingBytes: 72)
        badCmd[36] = 0xFF; badCmd[37] = 0xFF; badCmd[38] = 0x00; badCmd[39] = 0x00
        let badCmdDylib = dir.appendingPathComponent("BadCmd.dylib")
        try badCmd.write(to: badCmdDylib)
        if case .invalidDylib = LCTweakCompatibility.inspectItem(at: badCmdDylib) { }
        else { throw NSError(domain: "ReposTweaksTests", code: 9, userInfo: [NSLocalizedDescriptionKey: "overflowing cmdsize rejected"]) }

        // Valid fat arm64 accepted; fat containing 32-bit ARM slice rejected; overlapping fat rejected.
        let fatGood = dir.appendingPathComponent("FatGood.dylib")
        try makeFatMachO(slices: [(cputype: 0x0100_000C, data: validMachO, overlapPrevious: false)]).write(to: fatGood)
        try require(LCTweakCompatibility.inspectItem(at: fatGood) == .supportedDylib, "valid fat arm64 accepted")

        let fatArm32 = dir.appendingPathComponent("FatArm32.dylib")
        try makeFatMachO(slices: [
            (cputype: 0x0100_000C, data: validMachO, overlapPrevious: false),
            (cputype: 12, data: Data(repeating: 0, count: 64), overlapPrevious: false)
        ]).write(to: fatArm32)
        if case .invalidDylib = LCTweakCompatibility.inspectItem(at: fatArm32) { }
        else { throw NSError(domain: "ReposTweaksTests", code: 12, userInfo: [NSLocalizedDescriptionKey: "fat arm32 slice rejected"]) }

        let fatOverlap = dir.appendingPathComponent("FatOverlap.dylib")
        try makeFatMachO(slices: [
            (cputype: 0x0100_000C, data: validMachO, overlapPrevious: false),
            (cputype: 0x0100_000C, data: validMachO, overlapPrevious: true)
        ]).write(to: fatOverlap)
        if case .invalidDylib = LCTweakCompatibility.inspectItem(at: fatOverlap) { }
        else { throw NSError(domain: "ReposTweaksTests", code: 13, userInfo: [NSLocalizedDescriptionKey: "overlapping fat slices rejected"]) }

        // .deb unsupported and disabled
        let deb = dir.appendingPathComponent("Old.deb")
        try Data("!<arch>\n".utf8).write(to: deb)
        try require(LCTweakCompatibility.inspectItem(at: deb) == .unsupportedDeb, "deb marked unsupported")
        try expectThrows("deb import blocked") {
            try LCTweakCompatibility.stageAndInstallTweak(from: deb, into: dest)
        }

        // Valid .framework bundle with genuine minimal arm64 Mach-O
        let goodFW = dir.appendingPathComponent("Good.framework", isDirectory: true)
        try FileManager.default.createDirectory(at: goodFW, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Good"], format: .xml, options: 0)
        try plist.write(to: goodFW.appendingPathComponent("Info.plist"))
        try validMachO.write(to: goodFW.appendingPathComponent("Good"))
        try require(LCTweakCompatibility.inspectItem(at: goodFW) == .supportedFramework(executableName: "Good"), "valid framework accepted")
        let fwRes = try LCTweakCompatibility.stageAndInstallTweak(from: goodFW, into: dest)
        try require(fwRes.isFolder && fwRes.isFramework && !fwRes.isTweak, "framework sets isFolder=true")

        // Framework missing CFBundleExecutable rejected
        let badFW = dir.appendingPathComponent("Bad.framework", isDirectory: true)
        try FileManager.default.createDirectory(at: badFW, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "x"], format: .xml, options: 0)
            .write(to: badFW.appendingPathComponent("Info.plist"))
        try expectThrows("framework missing CFBundleExecutable blocked") {
            try LCTweakCompatibility.stageAndInstallTweak(from: badFW, into: dest)
        }

        // Symlink inside framework rejected
        let symFW = dir.appendingPathComponent("Sym.framework", isDirectory: true)
        try FileManager.default.createDirectory(at: symFW, withIntermediateDirectories: true)
        try plist.write(to: symFW.appendingPathComponent("Info.plist"))
        try validMachO.write(to: symFW.appendingPathComponent("Good"))
        try FileManager.default.createSymbolicLink(at: symFW.appendingPathComponent("leak"), withDestinationURL: goodDylib)
        try expectThrows("symlink inside framework blocked") {
            try LCTweakCompatibility.stageAndInstallTweak(from: symFW, into: dest)
        }

        // Protected TweakLoader.dylib & invalid names
        try require(LCTweakCompatibility.isProtectedLoader(name: "TweakLoader.dylib"), "loader protected")
        try require(LCTweakCompatibility.isProtectedLoader(name: "TweakLoader.dylib.disabled"), "disabled loader protected")
        try expectThrows("path traversal rejected") { try LCTweakCompatibility.validateItemName("../escape") }
        try expectThrows("slash rejected") { try LCTweakCompatibility.validateItemName("a/b") }
        try expectThrows("empty rejected") { try LCTweakCompatibility.validateItemName("   ") }

        let priv = root.appendingPathComponent("priv")
        let shared = root.appendingPathComponent("shared")
        try require(LCTweakCompatibility.resolveTweakFolder(named: "AppA", isShared: true, privateRoot: priv, sharedRoot: shared) == shared.appendingPathComponent("AppA", isDirectory: true), "shared folder resolved")
        try require(LCTweakCompatibility.resolveTweakFolder(named: "AppA", isShared: false, privateRoot: priv, sharedRoot: shared) == priv.appendingPathComponent("AppA", isDirectory: true), "private folder resolved")
        try require(LCTweakCompatibility.resolveTweakFolder(named: "../x", isShared: true, privateRoot: priv, sharedRoot: shared) == nil, "traversal folder blocked")

        let leftover = try FileManager.default.contentsOfDirectory(atPath: dest.path).filter { $0.hasPrefix(".continuum-stage-") }
        try require(leftover.isEmpty, "no leftover staging directories")
    }
}
