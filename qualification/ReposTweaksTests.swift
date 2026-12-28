import Foundation
import CryptoKit
import Darwin

private func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if !(try condition()) {
        throw NSError(domain: "ReposTweaksTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

private func expectThrows<T>(_ message: String, _ body: () throws -> T) throws {
    do { _ = try body() } catch { return }
    throw NSError(domain: "ReposTweaksTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Expected throw: \(message)"])
}

private func expectThrowsAsync<T>(_ message: String, _ body: () async throws -> T) async throws {
    do { _ = try await body() } catch { return }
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

private func writeU32LE(_ data: inout Data, at offset: Int, _ v: UInt32) {
    var x = v.littleEndian
    withUnsafeBytes(of: &x) { raw in
        for i in 0..<4 { data[offset + i] = raw[i] }
    }
}

/// Builds a structurally valid minimal little-endian arm64 Mach-O with one
/// LC_SEGMENT_64 (__TEXT) + one section_64 (__text) and exact `paddingBytes`
/// between the end of load commands and the start of section data.
private func makeMinimalArm64MachO(paddingBytes: Int = 72, paddingFill: UInt8 = 0) -> Data {
    let headerSize: UInt32 = 32
    let segCmdSize: UInt32 = 72 + 80
    let textOffset: UInt32 = headerSize + segCmdSize + UInt32(paddingBytes)
    let textSize: UInt64 = 16

    var out = Data()
    appendU32LE(&out, 0xFEED_FACF) // MH_MAGIC_64
    appendU32LE(&out, 0x0100_000C) // CPU_TYPE_ARM64
    appendU32LE(&out, 0)           // cpusubtype
    appendU32LE(&out, 6)           // MH_DYLIB
    appendU32LE(&out, 1)           // ncmds
    appendU32LE(&out, segCmdSize)  // sizeofcmds
    appendU32LE(&out, 0)           // flags
    appendU32LE(&out, 0)           // reserved

    appendU32LE(&out, 0x19)        // LC_SEGMENT_64
    appendU32LE(&out, segCmdSize)
    var segName = Data("__TEXT".utf8)
    segName.append(Data(repeating: 0, count: 16 - segName.count))
    out.append(segName)
    appendU64LE(&out, 0)
    appendU64LE(&out, 0x4000)
    appendU64LE(&out, 0)
    appendU64LE(&out, UInt64(textOffset) + textSize)
    appendU32LE(&out, 5)
    appendU32LE(&out, 5)
    appendU32LE(&out, 1)           // nsects
    appendU32LE(&out, 0)

    var sectName = Data("__text".utf8)
    sectName.append(Data(repeating: 0, count: 16 - sectName.count))
    out.append(sectName)
    out.append(segName)
    appendU64LE(&out, 0)
    appendU64LE(&out, textSize)
    appendU32LE(&out, textOffset)
    appendU32LE(&out, 2)
    appendU32LE(&out, 0)
    appendU32LE(&out, 0)
    appendU32LE(&out, 0)
    appendU32LE(&out, 0)
    appendU32LE(&out, 0)
    appendU32LE(&out, 0)

    out.append(Data(repeating: paddingFill, count: paddingBytes))
    out.append(Data(repeating: 0x1F, count: Int(textSize)))
    return out
}

/// Simulates upstream LCMachOUtils LCPatchAddRPath inserting both LC_RPATH entries (44B + 28B = 72B).
private func simulateInsertRPath(at url: URL) throws -> String? {
    var data = try Data(contentsOf: url)
    let ncmds = data.withUnsafeBytes { $0.load(fromByteOffset: 16, as: UInt32.self).littleEndian }
    let sizeofcmds = data.withUnsafeBytes { $0.load(fromByteOffset: 20, as: UInt32.self).littleEndian }
    var cursor = 32 + Int(sizeofcmds)
    var added: UInt32 = 0
    for path in [LCTweakPolicy.requiredRPathExec, LCTweakPolicy.requiredRPathLoader] {
        let rawLen = path.utf8.count + 1
        let aligned = (rawLen + 7) & ~7
        let cmdsize = 12 + aligned
        var cmd = Data()
        appendU32LE(&cmd, 0x8000_001C) // LC_RPATH
        appendU32LE(&cmd, UInt32(cmdsize))
        appendU32LE(&cmd, 12)
        cmd.append(Data(path.utf8))
        cmd.append(Data(repeating: 0, count: aligned - path.utf8.count))
        for i in 0..<cmd.count { data[cursor + i] = cmd[i] }
        cursor += cmd.count
        added += UInt32(cmdsize)
    }
    writeU32LE(&data, at: 16, ncmds + 2)
    writeU32LE(&data, at: 20, sizeofcmds + added)
    try data.write(to: url)
    return nil
}

private func makeFatMachO(slices: [(cputype: UInt32, data: Data, overlapPrevious: Bool)]) -> Data {
    var out = Data()
    appendU32BE(&out, 0xCAFE_BABE)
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
        if !s.overlapPrevious { out.append(s.data) }
    }
    return out
}

@main
struct ReposTweaksTests {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try testURLValidation()
        try testSHA256AndPackageValidation(root: root)
        try testCatalogDecoding()
        try testSafeFileIOAndCache(root: root)
        try testRefreshTrackerAndSameDataFix()
        try testDownloadStateAndSyncCloser()
        try testRepositoryImportContract(root: root)
        try await testTweakCompatibility(root: root)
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
        try require(fd == -1 && closeCalls == 1, "single close on failed sync")
        try require((capturedError?.localizedDescription ?? "").contains("errno \(EIO)"), "errno preserved on failed sync")
        try ReposSyncCloser.syncAndClose(fd: &fd, sync: { _ in 0 }, closeFD: { _ in closeCalls += 1; return 0 })
        try require(closeCalls == 1, "second syncAndClose is a no-op")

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
        // The caller makes the folder, as the installer does.
        try FileManager.default.createDirectory(at: claimRoot, withIntermediateDirectories: false)
        let pkg = LCRepositoryPackage(file: staged, sha256: digest)
        let claimed = try pkg.claim(in: claimRoot)
        defer { try? FileManager.default.removeItem(at: claimed) }
        try require(try Data(contentsOf: claimed) == bytes, "claimed bytes match downloaded bytes")
        try require(!FileManager.default.fileExists(atPath: staged.path), "original file moved away by claim")
    }

    static func testTweakCompatibility(root: URL) async throws {
        let dir = root.appendingPathComponent("tweaks", isDirectory: true)
        let dest = root.appendingPathComponent("tweaks-dest", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        // Exact 72-byte zero padding arm64 Mach-O.
        let validMachO = makeMinimalArm64MachO(paddingBytes: 72)
        let goodDylib = dir.appendingPathComponent("Good.dylib")
        try validMachO.write(to: goodDylib)
        try require(LCTweakCompatibility.inspectItem(at: goodDylib) == .supportedDylib, "valid minimal arm64 Mach-O accepted")
        try require(LCTweakCompatibility.inspectRPathStatus(at: goodDylib) == .needsPatch, "unpatched binary needs rpath")

        // Patch failure aborts before publish; staging ends in .disabled (hidden from TweakLoader).
        var sawDisabledStaging = false
        try await expectThrowsAsync("patch failure aborts publish") {
            try await LCTweakCompatibility.stageAndInstallTweak(
                from: goodDylib,
                into: dest,
                patchBinary: { url in
                    sawDisabledStaging = LCTweakCompatibility.isStagingDirectoryName(url.deletingLastPathComponent().lastPathComponent)
                    return "simulated LCParseMachO error"
                },
                signBinary: { _, _ in .signed }
            )
        }
        try require(sawDisabledStaging, "patch ran inside .disabled staging directory")
        try require(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("Good.dylib").path), "failed patch did not publish")

        // Sign failure aborts before publish; destination never becomes visible while signing!
        var liveExistedDuringSign = true
        var signParentWasDisabled = false
        try await expectThrowsAsync("sign failure aborts publish") {
            try await LCTweakCompatibility.stageAndInstallTweak(
                from: goodDylib,
                into: dest,
                patchBinary: { url in do { return try simulateInsertRPath(at: url) } catch { return "sim failed" } },
                signBinary: { stagingDir, _ in
                    liveExistedDuringSign = FileManager.default.fileExists(atPath: dest.appendingPathComponent("Good.dylib").path)
                    signParentWasDisabled = LCTweakCompatibility.isStagingDirectoryName(stagingDir.lastPathComponent)
                    return .failed("signature verification failed")
                }
            )
        }
        try require(!liveExistedDuringSign, "live file did not exist during signing")
        try require(signParentWasDisabled, "signing used .disabled staging parent")
        try require(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("Good.dylib").path), "failed sign did not publish")

        // Full patch consuming ALL 72 bytes -> still valid on reload AND idempotent on re-import!
        let dylibRes = try await LCTweakCompatibility.stageAndInstallTweak(
            from: goodDylib,
            into: dest,
            patchBinary: { url in do { return try simulateInsertRPath(at: url) } catch { return "sim failed" } },
            signBinary: { _, _ in .signed }
        )
        try require(!dylibRes.isFolder && !dylibRes.isFramework && dylibRes.isTweak && dylibRes.signOutcome == .signed, "dylib install metadata")
        try require(LCTweakCompatibility.inspectItem(at: dylibRes.installedURL) == .supportedDylib, "patched binary with 0B remaining padding reloads validly")
        try require(LCTweakCompatibility.inspectRPathStatus(at: dylibRes.installedURL) == .alreadyPresent, "both desired rpaths detected")

        // Re-importing the already-patched binary skips patchBinary (idempotent)!
        var repatchCalled = false
        let dest2 = root.appendingPathComponent("tweaks-dest2", isDirectory: true)
        try FileManager.default.createDirectory(at: dest2, withIntermediateDirectories: true)
        let unsignedRes = try await LCTweakCompatibility.stageAndInstallTweak(
            from: dylibRes.installedURL,
            into: dest2,
            patchBinary: { _ in repatchCalled = true; return "should not run" },
            signBinary: { _, _ in .intentionallyUnsigned }
        )
        try require(!repatchCalled, "idempotent import skipped patchBinary when rpaths already present")
        try require(unsignedRes.signOutcome == .intentionallyUnsigned, "intentional unsigned mode preserved honestly")

        // Preserves original .disabled intent when importing a disabled file.
        let disabledSrc = dir.appendingPathComponent("Quiet.dylib.disabled")
        try validMachO.write(to: disabledSrc)
        let disabledRes = try await LCTweakCompatibility.stageAndInstallTweak(
            from: disabledSrc,
            into: dest,
            patchBinary: { url in do { return try simulateInsertRPath(at: url) } catch { return "sim failed" } },
            signBinary: { _, _ in .signed }
        )
        try require(disabledRes.installedURL.lastPathComponent == "Quiet.dylib.disabled", "disabled intent preserved")

        // Non-zero 72-byte padding span rejected for unsafe rpath insertion.
        let dirtyDylib = dir.appendingPathComponent("DirtyPad.dylib")
        try makeMinimalArm64MachO(paddingBytes: 72, paddingFill: 0xAA).write(to: dirtyDylib)
        if case .invalid(let reason) = LCTweakCompatibility.inspectRPathStatus(at: dirtyDylib) {
            try require(reason.contains("zero-initialized"), "dirty padding rejected: \(reason)")
        } else { throw NSError(domain: "ReposTweaksTests", code: 14, userInfo: [NSLocalizedDescriptionKey: "non-zero padding rejected"]) }

        // Insufficient padding (< 72 bytes) rejected for patching.
        let tightDylib = dir.appendingPathComponent("Tight.dylib")
        try makeMinimalArm64MachO(paddingBytes: 40).write(to: tightDylib)
        if case .invalid(let reason) = LCTweakCompatibility.inspectRPathStatus(at: tightDylib) {
            try require(reason.contains("padding"), "tight padding reason: \(reason)")
        } else { throw NSError(domain: "ReposTweaksTests", code: 6, userInfo: [NSLocalizedDescriptionKey: "insufficient padding rejected"]) }

        // Truncated, 32-bit, overflowing cmdsize, fat arm32, and overlapping fat rejected.
        let truncDylib = dir.appendingPathComponent("Trunc.dylib")
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01]).write(to: truncDylib)
        if case .invalidDylib = LCTweakCompatibility.inspectItem(at: truncDylib) { }
        else { throw NSError(domain: "ReposTweaksTests", code: 7, userInfo: [NSLocalizedDescriptionKey: "truncated Mach-O rejected"]) }

        var magic32 = Data(); appendU32LE(&magic32, 0xFEED_FACE); magic32.append(Data(repeating: 0, count: 64))
        let dylib32 = dir.appendingPathComponent("Arch32.dylib")
        try magic32.write(to: dylib32)
        if case .invalidDylib = LCTweakCompatibility.inspectItem(at: dylib32) { }
        else { throw NSError(domain: "ReposTweaksTests", code: 8, userInfo: [NSLocalizedDescriptionKey: "32-bit Mach-O rejected"]) }

        var badCmd = makeMinimalArm64MachO(paddingBytes: 72)
        badCmd[36] = 0xFF; badCmd[37] = 0xFF; badCmd[38] = 0x00; badCmd[39] = 0x00
        let badCmdDylib = dir.appendingPathComponent("BadCmd.dylib")
        try badCmd.write(to: badCmdDylib)
        if case .invalidDylib = LCTweakCompatibility.inspectItem(at: badCmdDylib) { }
        else { throw NSError(domain: "ReposTweaksTests", code: 9, userInfo: [NSLocalizedDescriptionKey: "overflowing cmdsize rejected"]) }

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
        try await expectThrowsAsync("deb import blocked") {
            try await LCTweakCompatibility.stageAndInstallTweak(from: deb, into: dest)
        }

        // Valid .framework bundle signed via .disabled staging parent
        let goodFW = dir.appendingPathComponent("Good.framework", isDirectory: true)
        try FileManager.default.createDirectory(at: goodFW, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Good"], format: .xml, options: 0)
        try plist.write(to: goodFW.appendingPathComponent("Info.plist"))
        try validMachO.write(to: goodFW.appendingPathComponent("Good"))
        try require(LCTweakCompatibility.inspectItem(at: goodFW) == .supportedFramework(executableName: "Good"), "valid framework accepted")
        var fwSignParentDisabled = false
        let fwRes = try await LCTweakCompatibility.stageAndInstallTweak(
            from: goodFW,
            into: dest,
            patchBinary: { url in do { return try simulateInsertRPath(at: url) } catch { return "sim failed" } },
            signBinary: { stagingDir, _ in
                fwSignParentDisabled = LCTweakCompatibility.isStagingDirectoryName(stagingDir.lastPathComponent)
                return .signed
            }
        )
        try require(fwRes.isFolder && fwRes.isFramework && !fwRes.isTweak && fwSignParentDisabled, "framework sets isFolder=true and signs via .disabled staging")
        try require(LCTweakCompatibility.inspectItem(at: fwRes.installedURL) == .supportedFramework(executableName: "Good"), "patched framework reloads validly")

        // Active stage holding flock must survive sweep.
        let activeStage = dest.appendingPathComponent(LCTweakCompatibility.makeStagingDirectoryName(), isDirectory: true)
        try FileManager.default.createDirectory(at: activeStage, withIntermediateDirectories: true)
        var activeLockFD = try LCTweakCompatibility.acquireStagingLock(in: activeStage)
        LCTweakCompatibility.sweepStaleStagingDirectories(under: dest)
        try require(FileManager.default.fileExists(atPath: activeStage.path), "active locked stage preserved during sweep")

        // Once lock is released (abandoned stage), sweep removes it.
        LCTweakCompatibility.releaseStagingLock(&activeLockFD)
        LCTweakCompatibility.sweepStaleStagingDirectories(under: dest)
        try require(!FileManager.default.fileExists(atPath: activeStage.path), "abandoned unlocked stage swept")

        // Unrelated user folders sharing the prefix must never match or be deleted.
        let userPrefixed = dest.appendingPathComponent(".continuum-stage-my-notes", isDirectory: true)
        let userPrefixedDisabled = dest.appendingPathComponent(".continuum-stage-stale.disabled", isDirectory: true)
        try FileManager.default.createDirectory(at: userPrefixed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userPrefixedDisabled, withIntermediateDirectories: true)
        try require(!LCTweakCompatibility.isStagingDirectoryName(userPrefixed.lastPathComponent), "user folder not treated as staging")
        try require(!LCTweakCompatibility.isStagingDirectoryName(userPrefixedDisabled.lastPathComponent), "non-UUID .disabled folder not treated as staging")
        LCTweakCompatibility.sweepStaleStagingDirectories(under: dest)
        try require(FileManager.default.fileExists(atPath: userPrefixed.path), "unrelated prefixed folder preserved")
        try require(FileManager.default.fileExists(atPath: userPrefixedDisabled.path), "unrelated non-UUID .disabled folder preserved")
        try? FileManager.default.removeItem(at: userPrefixed)
        try? FileManager.default.removeItem(at: userPrefixedDisabled)

        // Old lockless stage (simulating process suspended between mkdir and lock, or wall-clock jump)
        // must NOT be deleted just because its mtime is far in the past.
        let locklessStage = dest.appendingPathComponent(LCTweakCompatibility.makeStagingDirectoryName(), isDirectory: true)
        try FileManager.default.createDirectory(at: locklessStage, withIntermediateDirectories: true)
        let oldDate = Date(timeIntervalSince1970: 1_577_836_800) // 2020-01-01
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: locklessStage.path)
        LCTweakCompatibility.sweepStaleStagingDirectories(under: dest)
        try require(FileManager.default.fileExists(atPath: locklessStage.path), "old lockless stage retained regardless of age")

        // Interleaving: creator suspends after mkdir, sweeper sees ENOENT and retains dir,
        // creator then acquires lock and survives another sweep until it releases.
        var lateLockFD = try LCTweakCompatibility.acquireStagingLock(in: locklessStage)
        LCTweakCompatibility.sweepStaleStagingDirectories(under: dest)
        try require(FileManager.default.fileExists(atPath: locklessStage.path), "stage locked after sweeper ENOENT survives")
        LCTweakCompatibility.releaseStagingLock(&lateLockFD)
        LCTweakCompatibility.sweepStaleStagingDirectories(under: dest)
        try require(!FileManager.default.fileExists(atPath: locklessStage.path), "abandoned stage swept after lock release")
        try require(FileManager.default.fileExists(atPath: dylibRes.installedURL.path), "normal tweak untouched by sweep")

        // Active stage inside stageAndInstallTweak survives a concurrent sweep during signing.
        var stageSurvivedSweep = false
        let sweepTestSrc = dir.appendingPathComponent("SweepSurvive.dylib")
        try validMachO.write(to: sweepTestSrc)
        _ = try await LCTweakCompatibility.stageAndInstallTweak(
            from: sweepTestSrc,
            into: dest,
            patchBinary: { url in do { return try simulateInsertRPath(at: url) } catch { return "sim failed" } },
            signBinary: { stagingDir, _ in
                LCTweakCompatibility.sweepStaleStagingDirectories(under: dest)
                stageSurvivedSweep = FileManager.default.fileExists(atPath: stagingDir.path)
                return .signed
            }
        )
        try require(stageSurvivedSweep, "stage inside stageAndInstallTweak survived concurrent sweep")

        // Default LCTweakAdmission fails closed until host coordinator wires it.
        var defaultChangeDenied = false
        do { try LCTweakAdmission.change(keys: ["tweak:/tmp"]) {} }
        catch LCTweakValidationError.admissionUnavailable { defaultChangeDenied = true }
        try require(defaultChangeDenied, "unwired LCTweakAdmission.change fails closed")
        var defaultPrepareDenied = false
        do { try await LCTweakAdmission.prepare(keys: ["tweak:/tmp"]) {} }
        catch LCTweakValidationError.admissionUnavailable { defaultPrepareDenied = true }
        try require(defaultPrepareDenied, "unwired LCTweakAdmission.prepare fails closed")

        // Canonical mutation keys match PR #21 protocol (tweak: / tweak-tree:).
        let normDest = LCTweakCompatibility.normalizeTweakPath(dest)
        let folderA = dest.appendingPathComponent("FolderA.disabled", isDirectory: true)
        let folderAEnabled = dest.appendingPathComponent("FolderA", isDirectory: true)
        let folderKeys = LCTweakCompatibility.mutationKeys(
            forItem: folderA, in: dest, isFolder: true, isFramework: false, destinationURL: folderAEnabled
        )
        try require(folderKeys == [
            "tweak-tree:\(LCTweakCompatibility.normalizeTweakPath(folderA))",
            "tweak-tree:\(LCTweakCompatibility.normalizeTweakPath(folderAEnabled))"
        ], "folder toggle claims both disabled and enabled subtrees")
        let dylibKeys = LCTweakCompatibility.mutationKeys(
            forItem: dest.appendingPathComponent("Foo.dylib"), in: dest, isFolder: false, isFramework: false
        )
        try require(dylibKeys == ["tweak:\(normDest)"], "dylib mutation claims parent directory key")

        // Path normalization stays identical across symlinked parents and before/after creation.
        let realParent = root.appendingPathComponent("normReal", isDirectory: true)
        let linkParent = root.appendingPathComponent("normLink", isDirectory: true)
        try FileManager.default.createDirectory(at: realParent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkParent, withDestinationURL: realParent)
        let childReal = realParent.appendingPathComponent("CreatedLater", isDirectory: true)
        let childLink = linkParent.appendingPathComponent("CreatedLater", isDirectory: true)
        let beforeReal = LCTweakCompatibility.normalizeTweakPath(childReal)
        let beforeLink = LCTweakCompatibility.normalizeTweakPath(childLink)
        try require(beforeReal == beforeLink, "PR #16 nonexistent path normalizes symlinked ancestor identically")
        try FileManager.default.createDirectory(at: childReal, withIntermediateDirectories: true)
        let afterReal = LCTweakCompatibility.normalizeTweakPath(childReal)
        let afterLink = LCTweakCompatibility.normalizeTweakPath(childLink)
        try require(beforeReal == afterReal && afterReal == afterLink, "PR #16 normalized key matches before and after folder creation")

        // stageAndInstallTweak calls publish only after async signing, and cleans staging on publish denial.
        var events: [String] = []
        let deniedSrc = dir.appendingPathComponent("PublishDenied.dylib")
        try validMachO.write(to: deniedSrc)
        var publishThrew = false
        do {
            _ = try await LCTweakCompatibility.stageAndInstallTweak(
                from: deniedSrc,
                into: dest,
                patchBinary: { url in do { return try simulateInsertRPath(at: url) } catch { return "sim failed" } },
                signBinary: { _, _ in events.append("sign"); return .signed },
                publish: { _ in events.append("publish"); throw LCTweakValidationError.ioFailure("app is open") }
            )
        } catch {
            publishThrew = true
        }
        try require(publishThrew && events == ["sign", "publish"], "publish runs after async sign without holding lock")
        try require(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("PublishDenied.dylib").path), "denied publish leaves live tree untouched")

        // Protected TweakLoader.dylib, invalid names, shared/private resolution.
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

        let leftover = try FileManager.default.contentsOfDirectory(atPath: dest.path).filter { $0.hasPrefix(LCTweakPolicy.stagingPrefix) }
        try require(leftover.isEmpty, "no leftover staging directories")
    }
}
