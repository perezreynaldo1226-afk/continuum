import CryptoKit
import Foundation

private struct TestFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func check(_ condition: @autoclosure () throws -> Bool, _ name: String) throws {
    guard try condition() else { throw TestFailure(message: "FAIL: \(name)") }
    print("PASS: \(name)")
}

private func expectThrows<E: Error & Equatable>(_ expected: E, _ name: String, _ body: () throws -> Void) throws {
    do {
        try body()
    } catch let error as E {
        guard error == expected else {
            throw TestFailure(message: "FAIL: \(name) — expected \(expected), got \(error)")
        }
        print("PASS: \(name)")
        return
    } catch {
        throw TestFailure(message: "FAIL: \(name) — unexpected error \(error)")
    }
    throw TestFailure(message: "FAIL: \(name) — did not throw")
}

@main
struct BootstrapTransferTests {
    static let now = Date(timeIntervalSince1970: 2_000_000_000)
    static let ios27 = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
    static let ios16 = OperatingSystemVersion(majorVersion: 16, minorVersion: 6, patchVersion: 0)
    static let hostID = "com.example.continuum"
    static let team = "TEAM123456"
    static let udid = "00008120-0011223344556677"

    static func main() throws {
        let args = CommandLine.arguments
        guard args.count >= 3 else {
            throw TestFailure(message: "usage: bootstrap-transfer-tests <work-dir> <fixture-ipa>")
        }
        let workDir = URL(fileURLWithPath: args[1], isDirectory: true)
        let ipaURL = URL(fileURLWithPath: args[2])

        try testPairingValidation(workDir: workDir)
        try testCompatibilitySelection()
        try testBootstrapCoordinatorAndRecovery(workDir: workDir, ipaURL: ipaURL)
        try testSecureDeviceTransfer()
        print("All Phase 4 bootstrap, pairing, recovery, and secure transfer tests passed.")
    }

    // MARK: - Helpers

    private static func makeLockdownDict(udid: String = udid) -> [String: Any] {
        [
            "WiFiMACAddress": "aa:bb:cc:dd:ee:ff",
            "SystemBUID": "SYS-BUID-001",
            "RootPrivateKey": Data("root-priv-secret".utf8),
            "HostPrivateKey": Data("host-priv-secret".utf8),
            "HostID": "HOST-ID-001",
            "RootCertificate": Data("root-cert".utf8),
            "UDID": udid,
            "EscrowBag": Data("escrow-secret".utf8),
            "HostCertificate": Data("host-cert".utf8),
            "DeviceCertificate": Data("device-cert".utf8),
        ]
    }

    private static func makeRPPairingDict(identifier: String = "RP-PAIR-001") -> [String: Any] {
        [
            "identifier": identifier,
            "private_key": Data("rp-priv-secret".utf8),
            "public_key": Data("rp-pub-key".utf8),
        ]
    }

    private static func plistData(_ dict: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    private static func primaryBundles() -> [InstalledBundle] {
        let groups: Set<String> = ["group.com.SideStore.SideStore"]
        return [
            InstalledBundle(role: .host, identifier: hostID, appGroups: groups, usesHostProfile: false),
            InstalledBundle(role: .liveProcess, identifier: hostID + ".LiveProcess", appGroups: groups, usesHostProfile: false),
            InstalledBundle(role: .launchApp, identifier: hostID + ".LaunchAppExtension", appGroups: groups, usesHostProfile: false),
            InstalledBundle(role: .share, identifier: hostID + ".ShareExtension", appGroups: groups, usesHostProfile: false),
            InstalledBundle(role: .widget, identifier: hostID + ".LiveWidget", appGroups: groups, usesHostProfile: false),
        ]
    }

    private static func makeSignedFile(payload: Data, key: Curve25519.Signing.PrivateKey, id: String, context: Data) throws -> Data {
        let sig = try key.signature(for: context + payload)
        return try JSONSerialization.data(withJSONObject: [
            "keyID": id,
            "payload": payload.base64EncodedString(),
            "signature": sig.base64EncodedString(),
        ])
    }

    private static func makeKeyList(
        owner: Curve25519.Signing.PrivateKey,
        publisher: Curve25519.Signing.PrivateKey,
        epoch: Int = 1,
        untilOffset: TimeInterval = 3600,
        releaseFloor: Int = 0
    ) throws -> Data {
        let listPayload = try JSONSerialization.data(withJSONObject: [
            "schema": 1,
            "epoch": epoch,
            "releaseFloor": releaseFloor,
            "expiresAt": now.addingTimeInterval(untilOffset).timeIntervalSinceReferenceDate,
            "keys": [[
                "id": "rel1",
                "publicKey": publisher.publicKey.rawRepresentation.base64EncodedString(),
                "channels": ["beta"],
                "validFrom": now.addingTimeInterval(-60).timeIntervalSinceReferenceDate,
                "validUntil": now.addingTimeInterval(untilOffset).timeIntervalSinceReferenceDate,
            ]],
        ], options: .sortedKeys)
        return try makeSignedFile(payload: listPayload, key: owner, id: "root", context: UpdateRoot.context)
    }

    private static func makeRelease(
        ipaURL: URL,
        owner: Curve25519.Signing.PrivateKey,
        publisher: Curve25519.Signing.PrivateKey,
        sequence: Int = 10,
        minimumOS: String = "15.0"
    ) throws -> (UpdateRoot, PublisherKeys, VerifiedRelease) {
        let ipaBytes = try Data(contentsOf: ipaURL)
        let sha = updateHex(SHA256.hash(data: ipaBytes))
        let root = UpdateRoot(keys: ["root": owner.publicKey.rawRepresentation])
        let keys = try root.verify(makeKeyList(owner: owner, publisher: publisher), accepted: nil, now: now)
        let manifestPayload = try JSONSerialization.data(withJSONObject: [
            "schema": 1,
            "channel": "beta",
            "sequence": sequence,
            "version": "1.0.0",
            "build": "100",
            "variant": "primary",
            "minimumOS": minimumOS,
            "expiresAt": now.addingTimeInterval(86_400).timeIntervalSinceReferenceDate,
            "sources": ["livecontainer": String(repeating: "a", count: 40)],
            "artifact": ["size": ipaBytes.count, "sha256": sha],
            "bundles": [
                ["role": "host", "path": "", "identifier": hostID],
                ["role": "liveProcess", "path": "PlugIns/LiveProcess.appex", "identifier": hostID + ".LiveProcess"],
                ["role": "share", "path": "PlugIns/ShareExtension.appex", "identifier": hostID + ".ShareExtension"],
                ["role": "launchApp", "path": "Extensions/LaunchAppExtension.appex", "identifier": hostID + ".LaunchAppExtension"],
                ["role": "widget", "path": "PlugIns/LiveWidgetExtension.appex", "identifier": hostID + ".LiveWidget"],
            ],
        ])
        let signed = try makeSignedFile(payload: manifestPayload, key: publisher, id: "rel1", context: UpdateTrust.context)
        let verified = try UpdateTrust(publishers: keys, channel: "beta").verify(signed, accepted: nil, os: ios27, now: now)
        return (root, keys, verified)
    }

    // MARK: - 1. Pairing Validation Tests

    private static func testPairingValidation(workDir: URL) throws {
        let lockdownBytes = try plistData(makeLockdownDict())
        let lockMeta = try PairingRecordValidator.validate(data: lockdownBytes, expectedUDID: udid.uppercased(), os: ios16)
        try check(lockMeta.protocolType == .lockdown && lockMeta.udidVerifiedLocally && lockMeta.keyCount == 10, "valid lockdown record accepted and UDID matched case-insensitively")
        let encodedLockMeta = String(data: try JSONEncoder().encode(lockMeta), encoding: .utf8) ?? ""
        try check(!encodedLockMeta.contains("root-priv-secret") && !encodedLockMeta.contains("escrow-secret"), "validated metadata contains zero raw pairing secrets")

        let rpBytes = try plistData(makeRPPairingDict())
        let rpMeta = try PairingRecordValidator.validate(data: rpBytes, os: ios27)
        try check(rpMeta.protocolType == .rppairing && !rpMeta.udidVerifiedLocally && rpMeta.identifier == "RP-PAIR-001", "valid rppairing record accepted on iOS 27 without claiming local UDID match")

        // OS mismatch.
        try expectThrows(.unsupportedForOS(protocolType: .rppairing, osMajor: 16), "rppairing refused on iOS 16") {
            _ = try PairingRecordValidator.validate(data: rpBytes, os: ios16)
        }
        try expectThrows(.unsupportedForOS(protocolType: .lockdown, osMajor: 27), "lockdown refused on iOS 27") {
            _ = try PairingRecordValidator.validate(data: lockdownBytes, os: ios27)
        }

        // UDID mismatch.
        try expectThrows(.udidMismatch, "lockdown UDID mismatch rejected") {
            _ = try PairingRecordValidator.validate(data: lockdownBytes, expectedUDID: "DIFFERENT-UDID", os: ios16)
        }

        // Missing key.
        var missingDict = makeRPPairingDict()
        missingDict.removeValue(forKey: "public_key")
        try expectThrows(.missingKeys(protocolType: .rppairing, keys: ["public_key"]), "missing rppairing key rejected") {
            _ = try PairingRecordValidator.validate(data: try plistData(missingDict), preferred: .rppairing)
        }

        // Wrong type & empty value.
        var wrongTypeDict = makeRPPairingDict()
        wrongTypeDict["public_key"] = "not-data"
        try expectThrows(.invalidFieldType(protocolType: .rppairing, key: "public_key"), "wrong field type rejected") {
            _ = try PairingRecordValidator.validate(data: try plistData(wrongTypeDict), preferred: .rppairing)
        }
        var emptyDict = makeRPPairingDict()
        emptyDict["private_key"] = Data()
        try expectThrows(.emptyField(protocolType: .rppairing, key: "private_key"), "empty private_key rejected") {
            _ = try PairingRecordValidator.validate(data: try plistData(emptyDict), preferred: .rppairing)
        }

        // Ambiguous dual-format plist refused unless preferred specified.
        var both = makeLockdownDict()
        for (k, v) in makeRPPairingDict() { both[k] = v }
        let bothBytes = try plistData(both)
        try expectThrows(.ambiguousFormat, "dual-format pairing plist rejected without preferred protocol") {
            _ = try PairingRecordValidator.validate(data: bothBytes)
        }
        let disambig = try PairingRecordValidator.validate(data: bothBytes, preferred: .rppairing, os: ios27)
        try check(disambig.protocolType == .rppairing, "dual-format pairing plist accepted with explicit preferred protocol")

        // Oversized payload refused.
        try expectThrows(.tooLarge, "oversized pairing file rejected") {
            _ = try PairingRecordValidator.validate(data: Data(repeating: 0x41, count: PairingRecordValidator.maxBytes + 1))
        }

        // Symlink refusal via UpdateFile.read (O_NOFOLLOW).
        let dir = workDir.appendingPathComponent("pairing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let realFile = dir.appendingPathComponent("real.plist")
        let linkFile = dir.appendingPathComponent("link.plist")
        try rpBytes.write(to: realFile)
        try FileManager.default.createSymbolicLink(at: linkFile, withDestinationURL: realFile)
        try expectThrows(.unreadable, "symlink pairing file refused") {
            _ = try PairingRecordValidator.validateFile(at: linkFile, os: ios27)
        }
    }

    // MARK: - 2. Compatibility & Method Selection Tests

    private static func testCompatibilitySelection() throws {
        let owner = Curve25519.Signing.PrivateKey()
        let publisher = Curve25519.Signing.PrivateKey()
        let root = UpdateRoot(keys: ["root": owner.publicKey.rawRepresentation])
        let keys = try root.verify(makeKeyList(owner: owner, publisher: publisher), accepted: nil, now: now)
        let manifest = try JSONSerialization.data(withJSONObject: [
            "schema": 1, "channel": "beta", "sequence": 1, "version": "1.0.0", "build": "1",
            "variant": "primary", "minimumOS": "17.0",
            "expiresAt": now.addingTimeInterval(3600).timeIntervalSinceReferenceDate,
            "sources": ["livecontainer": String(repeating: "b", count: 40)],
            "artifact": ["size": 100, "sha256": String(repeating: "0", count: 64)],
            "bundles": [
                ["role": "host", "path": "", "identifier": hostID],
                ["role": "liveProcess", "path": "PlugIns/LiveProcess.appex", "identifier": hostID + ".LiveProcess"],
            ],
        ])
        let signed = try makeSignedFile(payload: manifest, key: publisher, id: "rel1", context: UpdateTrust.context)
        let release = try UpdateTrust(publishers: keys, channel: "beta").verify(signed, accepted: nil, os: ios27, now: now)
        let target = CopyIdentity(sequence: 1, version: "1.0.0", build: "1", team: team, bundles: primaryBundles())
        let signer = UpdateSigner(team: team, certificateSerial: "CERT1", hasPrivateKey: true, expiresAt: now.addingTimeInterval(86_400))
        let portal = PortalSnapshot(team: team, takenAt: now, isComplete: true, identifiers: [], remaining: 5)

        // Default unverified OS -> computerAssistedFallback (never advertises universal computer-free support).
        let unverified = InstallCompatibilityEvaluator.evaluate(
            release: release, target: target, signer: signer, portal: portal, pendingRequests: [],
            capability: BootstrapCapability(os: ios27, availableDiskBytes: 500_000_000, requiredDiskBytes: 100_000_000),
            now: now
        )
        try check(unverified.selectedMethod == .computerAssistedFallback, "unverified OS defaults to computer-assisted fallback")

        // Verified OS + explicit consent -> experimental onDeviceLoopbackPairing.
        let experimental = InstallCompatibilityEvaluator.evaluate(
            release: release, target: target, signer: signer, portal: portal, pendingRequests: [],
            capability: BootstrapCapability(
                os: ios27, verifiedOnDevicePairingMajorVersions: [27], hasUserConsentedTerminal: true,
                availableDiskBytes: 500_000_000, requiredDiskBytes: 100_000_000
            ),
            now: now
        )
        try check(experimental.selectedMethod == .onDeviceLoopbackPairing && experimental.selectedMethod.isExperimental && !experimental.warnings.isEmpty, "verified OS with consent selects experimental on-device pairing with warning")

        // OS below minimumOS, Int.max active slots, and expired cert -> incompatible.
        let expiredSigner = UpdateSigner(team: team, certificateSerial: "CERT1", hasPrivateKey: false, expiresAt: now.addingTimeInterval(-10))
        let incompat = InstallCompatibilityEvaluator.evaluate(
            release: release, target: target, signer: expiredSigner, portal: portal, pendingRequests: [],
            capability: BootstrapCapability(
                os: ios16, activeHostAppsOnDevice: Int.max,
                availableDiskBytes: 10, requiredDiskBytes: 1000
            ),
            now: now
        )
        if case .incompatible(let reasons) = incompat.status {
            try check(reasons.count >= 4, "incompatible device reports OS, cert, disk, and slot overflow without trapping")
        } else {
            throw TestFailure(message: "expected incompatible report")
        }
    }

    // MARK: - 3. Bootstrap Coordinator & Recovery Tests

    private static func testBootstrapCoordinatorAndRecovery(workDir: URL, ipaURL: URL) throws {
        let owner = Curve25519.Signing.PrivateKey()
        let publisher = Curve25519.Signing.PrivateKey()
        let (root, keys, release) = try makeRelease(ipaURL: ipaURL, owner: owner, publisher: publisher)
        let target = CopyIdentity(sequence: 10, version: "1.0.0", build: "100", team: team, bundles: primaryBundles())
        let allIDs = target.bundles.map(\.identifier)
        let widgetID = hostID + ".LiveWidget"
        let fourIDs = allIDs.filter { $0 != widgetID }
        let rpBytes = try plistData(makeRPPairingDict())
        let rpMeta = try PairingRecordValidator.validate(data: rpBytes, os: ios27)
        let signer = UpdateSigner(team: team, certificateSerial: "CERT1", hasPrivateKey: true, expiresAt: now.addingTimeInterval(86_400))
        let cap = BootstrapCapability(os: ios27, existingPairing: rpMeta, availableDiskBytes: 500_000_000, requiredDiskBytes: 100_000)

        // Scenario A: Happy-path fresh install with 1 missing App ID, ambiguous-safe registration, staging, install, and pairing handoff.
        let dirA = workDir.appendingPathComponent("bootA-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        var regCalls = 0
        var stageCalls = 0
        var installCalls = 0
        let adaptersA = BootstrapAdapters(
            registerAppID: { _ in regCalls += 1 },
            stagePackage: { _, _ in stageCalls += 1 },
            installPackage: { _ in installCalls += 1; return true },
            currentBootID: { "BOOT-1" }
        )
        let jA = try BootstrapJournal(folder: dirA, root: root, channel: "beta", os: ios27)
        try jA.adopt(keys)
        let fourPortal = PortalSnapshot(team: team, takenAt: now, isComplete: true, identifiers: fourIDs, remaining: 1)
        let report = try jA.begin(release: release, packageURL: ipaURL, target: target, expectedDeviceUDID: udid, pairingData: rpBytes, signer: signer, portal: fourPortal, capability: cap, at: now)
        try check(report.selectedMethod == .existingPairingImport, "bootstrap begins with validated existing pairing")
        try check(jA.next == .register(widgetID), "missing widget ID queued for registration")

        try jA.registerNext(at: now, portal: fourPortal, adapters: adaptersA)
        try check(regCalls == 1 && jA.next == .checkRegistration(widgetID), "registration stays .unknown until fresh portal confirms it")

        // Equal timestamp cannot settle open request.
        try expectThrows(.portalUnusable, "equal-timestamp portal cannot settle open App ID request") {
            _ = try jA.checkRegistrations(portal: fourPortal, at: now)
        }
        // Strictly newer portal confirms widget registered.
        let later = now.addingTimeInterval(30)
        let fivePortal = PortalSnapshot(team: team, takenAt: later, isComplete: true, identifiers: allIDs, remaining: 0)
        let found = try jA.checkRegistrations(portal: fivePortal, at: later)
        try check(found == [widgetID] && jA.next == .stage, "strictly-newer portal settles registration and advances to stage")

        _ = try jA.stage(packageURL: ipaURL, at: later, adapters: adaptersA)
        try check(stageCalls == 1 && jA.next == .install, "verified archive staged with unique UUID")

        try jA.install(at: later, adapters: adaptersA)
        try check(installCalls == 1 && jA.next == .restartAndVerify, "install dispatched and requires post-restart evidence")

        // Same boot session rejected.
        let sameBootLaunch = LaunchEvidence(boot: "BOOT-1", identity: target, dataReady: true)
        let goodHandoff = PairingHandoffEvidence(protocolType: .rppairing, fingerprint: rpMeta.fingerprint, deviceUDID: udid, minimuxerConnected: true)
        try expectThrows(.evidenceDoesNotMatch, "same boot session cannot confirm install") {
            try jA.confirmInstalled(launch: sameBootLaunch, pairingHandoff: goodHandoff)
        }

        // New boot + matching identity + matching pairing handoff confirms install.
        let newBootLaunch = LaunchEvidence(boot: "BOOT-2", identity: target, dataReady: true)
        try jA.confirmInstalled(launch: newBootLaunch, pairingHandoff: goodHandoff)
        try check(jA.next == .none && jA.attempt?.phase == .installed, "new boot + verified identity + pairing handoff completes bootstrap")

        // Scenario B: Ambiguous registration persists across abandon() and blocks re-send.
        let dirB = workDir.appendingPathComponent("bootB-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let jB = try BootstrapJournal(folder: dirB, root: root, channel: "beta", os: ios27)
        try jB.adopt(keys)
        _ = try jB.begin(release: release, packageURL: ipaURL, target: target, expectedDeviceUDID: udid, pairingData: rpBytes, signer: signer, portal: fourPortal, capability: cap, at: now)
        struct SimulatedDrop: Error {}
        let dropAdapters = BootstrapAdapters(
            registerAppID: { _ in throw SimulatedDrop() },
            stagePackage: { _, _ in },
            installPackage: { _ in nil },
            currentBootID: { "BOOT-1" }
        )
        try expectThrows(.ambiguousResult, "dropped registration surfaces ambiguousResult") {
            try jB.registerNext(at: now, portal: fourPortal, adapters: dropAdapters)
        }
        try jB.abandon()
        try check(jB.attempt == nil && jB.openRequests.count == 1, "abandon preserves unsettled .unknown App ID request")

        // Re-opening journal from disk preserves open request and blocks fresh begin().
        let jBReopen = try BootstrapJournal(folder: dirB, root: root, channel: "beta", os: ios27)
        let newerFourPortal = PortalSnapshot(team: team, takenAt: later, isComplete: true, identifiers: fourIDs, remaining: 1)
        try expectThrows(.compatibilityRefused, "reopened journal blocks new begin while .unknown request is unresolved") {
            _ = try jBReopen.begin(release: release, packageURL: ipaURL, target: target, expectedDeviceUDID: udid, pairingData: rpBytes, signer: signer, portal: newerFourPortal, capability: cap, at: later)
        }

        // Scenario C: Mismatched pairing handoff moves attempt into .needsRecovery(.pairingMismatch).
        let dirC = workDir.appendingPathComponent("bootC-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dirC, withIntermediateDirectories: true)
        let jC = try BootstrapJournal(folder: dirC, root: root, channel: "beta", os: ios27)
        try jC.adopt(keys)
        let readyPortal = PortalSnapshot(team: team, takenAt: now, isComplete: true, identifiers: allIDs, remaining: 0)
        _ = try jC.begin(release: release, packageURL: ipaURL, target: target, expectedDeviceUDID: udid, pairingData: rpBytes, signer: signer, portal: readyPortal, capability: cap, at: now)
        _ = try jC.stage(packageURL: ipaURL, at: now, adapters: adaptersA)
        try jC.install(at: now, adapters: adaptersA)
        let badHandoff = PairingHandoffEvidence(protocolType: .rppairing, fingerprint: "deadbeef", deviceUDID: "WRONG", minimuxerConnected: true)
        try expectThrows(.evidenceDoesNotMatch, "mismatched pairing handoff refused") {
            try jC.confirmInstalled(launch: newBootLaunch, pairingHandoff: badHandoff)
        }
        try check(jC.next == .recover(.pairingMismatch), "mismatched pairing handoff enters .needsRecovery(.pairingMismatch)")

        // Recovery guidance never auto-retries and respects SigningDiagnostics provenance.
        let ambigGuide = BootstrapJournal.recoveryGuidance(
            for: .installAmbiguous(boot: "BOOT-1"),
            errorInput: .init(source: "untrusted", code: "noVPN", transactionState: .dispatchedOrUncertain)
        )
        try check(!ambigGuide.allowsAutoRetry && ambigGuide.requiresNewBootOrStateCheck && ambigGuide.diagnostic.category == .ambiguousTransaction && ambigGuide.diagnostic.typedCode == nil, "recovery guidance never auto-retries and preserves diagnostic provenance rules")

        // Publisher revocation mid-flight halts stage().
        let revokedKeys = try root.verify(makeKeyList(owner: owner, publisher: publisher, epoch: 2, untilOffset: -10, releaseFloor: 0), accepted: keys.accepted, now: now.addingTimeInterval(-20))
        let dirD = workDir.appendingPathComponent("bootD-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dirD, withIntermediateDirectories: true)
        let jD = try BootstrapJournal(folder: dirD, root: root, channel: "beta", os: ios27)
        try jD.adopt(keys)
        _ = try jD.begin(release: release, packageURL: ipaURL, target: target, expectedDeviceUDID: udid, pairingData: rpBytes, signer: signer, portal: readyPortal, capability: cap, at: now)
        try jD.adopt(revokedKeys)
        try expectThrows(.publisherNotAllowed, "expired/revoked publisher key halts stage()") {
            _ = try jD.stage(packageURL: ipaURL, at: now, adapters: adaptersA)
        }
    }

    // MARK: - 4. Secure Device-to-Device Transfer Tests

    private static func testSecureDeviceTransfer() throws {
        // Hard-refused secret payload kinds.
        let forbidden: [TransferPayloadKind] = [.appleCredentials, .anisetteData, .signingPrivateKey, .pairingSecret]
        for kind in forbidden {
            try expectThrows(.forbiddenPayloadKind(kind), "forbidden transfer kind \(kind.rawValue) refused") {
                _ = try TransferHeader(kind: kind, totalBytes: 10, payloadSHA256: String(repeating: "0", count: 64), createdAt: now, expiresAt: now.addingTimeInterval(60))
            }
        }

        // Multi-chunk happy path (> 64 KiB -> 2 chunks).
        let payload = Data((0..<(TransferHeader.maxChunkBytes + 512)).map { UInt8($0 % 251) })
        let digest = updateHex(SHA256.hash(data: payload))
        let header = try TransferHeader(kind: .encryptedBackupBundle, totalBytes: payload.count, payloadSHA256: digest, createdAt: now, expiresAt: now.addingTimeInterval(120))
        try check(header.totalChunks == 2, "multi-chunk header splits payload over 64 KiB")

        let sender = try SecureTransferSession(role: .sender, header: header)
        let receiver = try SecureTransferSession(role: .receiver)

        let hs = try sender.localHandshake()
        let recvPub = try receiver.acceptHandshake(hs, at: now)
        try sender.acceptPeerPublicKey(recvPub, at: now)

        try check(sender.sasCode != nil && sender.sasCode == receiver.sasCode && sender.sasCode!.count == 6, "both peers derive identical 6-digit SAS code")

        // Sending before SAS confirmation is refused.
        try expectThrows(.sasNotConfirmed, "sender refuses to seal chunks before SAS confirmation") {
            _ = try sender.sealChunks(for: payload, at: now)
        }

        try sender.confirmSAS(sender.sasCode!, at: now)
        try receiver.confirmSAS(receiver.sasCode!, at: now)

        let frames = try sender.sealChunks(for: payload, at: now)
        try check(frames.count == 2, "sender seals exact chunk count")

        // Out-of-order chunk rejected without closing, then ordered delivery succeeds.
        try expectThrows(.outOfOrderChunk(expected: 0, received: 1), "out-of-order chunk rejected") {
            try receiver.openChunk(frames[1], at: now)
        }
        try receiver.openChunk(frames[0], at: now)
        // Truncated finalize rejected.
        try expectThrows(.incompleteTransfer, "truncated transfer refused before final chunk") {
            _ = try receiver.finalize(at: now)
        }
        // Replayed chunk 0 rejected.
        try expectThrows(.outOfOrderChunk(expected: 1, received: 0), "replayed chunk rejected") {
            try receiver.openChunk(frames[0], at: now)
        }
        // Cross-session frame rejected.
        let wrongSessionFrame = TransferFrame(sessionID: UUID(), chunkIndex: 1, totalChunks: 2, isFinal: true, ciphertextCombined: frames[1].ciphertextCombined)
        try expectThrows(.crossSessionFrame, "cross-session frame rejected") {
            try receiver.openChunk(wrongSessionFrame, at: now)
        }

        try receiver.openChunk(frames[1], at: now)
        let received = try receiver.finalize(at: now)
        try check(received == payload, "receiver reconstructs exact authenticated payload")

        // Single-use session closed after completion.
        try expectThrows(.sessionClosed, "completed sender refuses reuse") {
            _ = try sender.sealChunks(for: payload, at: now)
        }
        try expectThrows(.sessionClosed, "completed receiver refuses reuse") {
            _ = try receiver.finalize(at: now)
        }

        // Wrong SAS closes session fail-closed.
        let s2 = try SecureTransferSession(role: .sender, header: header)
        let r2 = try SecureTransferSession(role: .receiver)
        let r2Pub = try r2.acceptHandshake(try s2.localHandshake(), at: now)
        try s2.acceptPeerPublicKey(r2Pub, at: now)
        let wrongSAS = (s2.sasCode == "000000") ? "111111" : "000000"
        try expectThrows(.sasMismatch, "wrong SAS confirmation rejected") {
            try r2.confirmSAS(wrongSAS, at: now)
        }
        try check(r2.state == .closed, "wrong SAS closes session")

        // Tampered ciphertext rejected.
        let s3 = try SecureTransferSession(role: .sender, header: header)
        let r3 = try SecureTransferSession(role: .receiver)
        let r3Pub = try r3.acceptHandshake(try s3.localHandshake(), at: now)
        try s3.acceptPeerPublicKey(r3Pub, at: now)
        try s3.confirmSAS(s3.sasCode!, at: now)
        try r3.confirmSAS(r3.sasCode!, at: now)
        let f3 = try s3.sealChunks(for: payload, at: now)
        var tamperedBytes = f3[0].ciphertextCombined
        tamperedBytes[tamperedBytes.count - 1] ^= 0xFF
        let tamperedFrame = TransferFrame(sessionID: f3[0].sessionID, chunkIndex: 0, totalChunks: 2, isFinal: false, ciphertextCombined: tamperedBytes)
        try expectThrows(.authenticationFailed, "tampered AEAD tag rejected") {
            try r3.openChunk(tamperedFrame, at: now)
        }
        try check(r3.state == .closed, "tampered frame closes session")

        // Expired session rejected.
        let s4 = try SecureTransferSession(role: .sender, header: header)
        let r4 = try SecureTransferSession(role: .receiver)
        try expectThrows(.sessionExpired, "expired transfer handshake rejected") {
            _ = try r4.acceptHandshake(try s4.localHandshake(), at: now.addingTimeInterval(121))
        }
    }
}
