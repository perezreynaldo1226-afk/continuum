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

private struct MockPairingVerifier: PairingDeviceVerifier {
    let actualUDID: String
    let authenticated: Bool
    let connected: Bool

    func verifyPairing(
        approvedBytes: Data,
        metadata: ValidatedPairingMetadata,
        expectedDeviceUDID: String
    ) throws -> DevicePairingProof {
        DevicePairingProof(
            verifiedRawDigest: updateHex(SHA256.hash(data: approvedBytes)),
            protocolType: metadata.protocolType,
            authenticatedDeviceUDID: actualUDID,
            deviceAuthenticated: authenticated,
            minimuxerConnected: connected
        )
    }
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

    private static func defaultMapping() -> BootstrapIdentityMapping {
        BootstrapIdentityMapping(
            team: team,
            hostIdentifier: hostID,
            appGroups: ["group.com.SideStore.SideStore"],
            otherCopyIdentifiers: []
        )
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
        try check(lockMeta.protocolType == .lockdown && lockMeta.udidVerifiedLocally && lockMeta.keyCount == 10, "valid lockdown record accepted and UDID matched")
        try check(!lockMeta.description.contains(udid) && !lockMeta.description.contains(lockMeta.rawDigest) && !lockMeta.description.contains(lockMeta.canonicalFingerprint), "redactedSummary omits linkable UDID/digests")

        let encodedLockMeta = String(data: try JSONEncoder().encode(lockMeta), encoding: .utf8) ?? ""
        try check(!encodedLockMeta.contains("root-priv-secret") && !encodedLockMeta.contains("escrow-secret"), "metadata contains zero raw pairing secrets")

        // Strict mode rejects extra smuggled keys.
        var extraDict = makeRPPairingDict()
        extraDict["unexpected"] = "smuggled"
        try expectThrows(PairingValidationError.unexpectedKeys(protocolType: .rppairing, keys: ["unexpected"]), "strict mode rejects extra keys") {
            _ = try PairingRecordValidator.validate(data: try plistData(extraDict), os: ios27)
        }
        // Non-strict mode still reflects excluded key in rawDigest.
        let rpBytes = try plistData(makeRPPairingDict())
        let rpMeta = try PairingRecordValidator.validate(data: rpBytes, os: ios27)
        let rpExtraMeta = try PairingRecordValidator.validate(data: try plistData(extraDict), os: ios27, strictKeys: false)
        try check(rpExtraMeta.rawDigest != rpMeta.rawDigest && rpExtraMeta.canonicalFingerprint == rpMeta.canonicalFingerprint, "rawDigest distinguishes extra bytes even when canonicalFingerprint matches")

        try expectThrows(PairingValidationError.unsupportedForOS(protocolType: .rppairing, osMajor: 16), "rppairing refused on iOS 16") {
            _ = try PairingRecordValidator.validate(data: rpBytes, os: ios16)
        }
        try expectThrows(PairingValidationError.unsupportedForOS(protocolType: .lockdown, osMajor: 27), "lockdown refused on iOS 27") {
            _ = try PairingRecordValidator.validate(data: lockdownBytes, os: ios27)
        }
        try expectThrows(PairingValidationError.udidMismatch, "lockdown UDID mismatch rejected") {
            _ = try PairingRecordValidator.validate(data: lockdownBytes, expectedUDID: "DIFFERENT-UDID", os: ios16)
        }

        // Ambiguous dual-format plist refused unless preferred specified.
        var both = makeLockdownDict()
        for (k, v) in makeRPPairingDict() { both[k] = v }
        let bothBytes = try plistData(both)
        try expectThrows(PairingValidationError.ambiguousFormat, "dual-format pairing plist rejected without preferred protocol") {
            _ = try PairingRecordValidator.validate(data: bothBytes)
        }
        let disambig = try PairingRecordValidator.validate(data: bothBytes, preferred: .rppairing, os: ios27, strictKeys: false)
        try check(disambig.protocolType == .rppairing, "dual-format accepted with explicit preferred protocol")

        // Symlink refusal via UpdateFile.read (O_NOFOLLOW).
        let dir = workDir.appendingPathComponent("pairing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let realFile = dir.appendingPathComponent("real.plist")
        let linkFile = dir.appendingPathComponent("link.plist")
        try rpBytes.write(to: realFile)
        try FileManager.default.createSymbolicLink(at: linkFile, withDestinationURL: realFile)
        try expectThrows(PairingValidationError.unreadable, "symlink pairing file refused") {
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
        let signer = UpdateSigner(team: team, certificateSerial: "CERT1", hasPrivateKey: true, expiresAt: now.addingTimeInterval(86_400))
        let portal = PortalSnapshot(team: team, takenAt: now, isComplete: true, identifiers: [], remaining: 5)

        // Exact OS build matching: nil, blank, or mismatched builds MUST return false.
        let qualified = Set([QualifiedOSBuild(major: 27, minor: 0, patch: 0, build: "24A100")])
        try check(!QualifiedOSBuild(major: 27, minor: 0, patch: 0, build: nil).matches(os: ios27, build: "24A100"), "nil approved build rejected")
        try check(!QualifiedOSBuild(major: 27, minor: 0, patch: 0, build: "   ").matches(os: ios27, build: "24A100"), "blank approved build rejected")
        try check(!QualifiedOSBuild(major: 27, minor: 0, patch: 0, build: "24A100").matches(os: ios27, build: nil), "nil device build rejected")
        try check(!QualifiedOSBuild(major: 27, minor: 0, patch: 0, build: "24A100").matches(os: ios27, build: "  "), "blank device build rejected")

        let wrongBuild = InstallCompatibilityEvaluator.evaluate(
            release: release, mapping: defaultMapping(), signer: signer, portal: portal, pendingRequests: [],
            capability: BootstrapCapability(
                os: ios27, osBuild: "24A101", qualifiedOnDevicePairingBuilds: qualified, hasUserConsentedTerminal: true,
                availableDiskBytes: 500_000_000, requiredDiskBytes: 100_000_000
            ),
            now: now
        )
        if case .compatibleWithFallback(let method, let note) = wrongBuild.status {
            try check(method == .computerAssistedFallback && !note.isEmpty, "unqualified OS build returns compatibleWithFallback")
        } else {
            throw TestFailure(message: "expected compatibleWithFallback for unqualified build, got \(wrongBuild.status)")
        }

        let noQualifiedBuilds = InstallCompatibilityEvaluator.evaluate(
            release: release, mapping: defaultMapping(), signer: signer, portal: portal, pendingRequests: [],
            capability: BootstrapCapability(
                os: ios27, osBuild: nil, qualifiedOnDevicePairingBuilds: [], hasUserConsentedTerminal: true,
                availableDiskBytes: 500_000_000, requiredDiskBytes: 100_000_000
            ),
            now: now
        )
        if case .compatibleWithFallback(let method, let note) = noQualifiedBuilds.status {
            try check(method == .computerAssistedFallback && !note.isEmpty, "missing qualified builds still requires explicit fallback acceptance")
        } else {
            throw TestFailure(message: "expected compatibleWithFallback when no qualified builds exist, got \(noQualifiedBuilds.status)")
        }

        // Exact qualified OS/build + consent selects experimental on-device loopback pairing.
        let matched = InstallCompatibilityEvaluator.evaluate(
            release: release, mapping: defaultMapping(), signer: signer, portal: portal, pendingRequests: [],
            capability: BootstrapCapability(
                os: ios27, osBuild: "24A100", qualifiedOnDevicePairingBuilds: qualified, hasUserConsentedTerminal: true,
                availableDiskBytes: 500_000_000, requiredDiskBytes: 100_000_000
            ),
            now: now
        )
        try check(matched.selectedMethod == .onDeviceLoopbackPairing && matched.status == .compatible(method: .onDeviceLoopbackPairing), "exact qualified OS/build with consent selects experimental on-device pairing")

        // Overflow safety + invalid cert + disk check.
        let badSigner = UpdateSigner(team: team, certificateSerial: "", hasPrivateKey: false, expiresAt: now.addingTimeInterval(-10))
        let incompat = InstallCompatibilityEvaluator.evaluate(
            release: release, mapping: defaultMapping(), signer: badSigner, portal: portal, pendingRequests: [],
            capability: BootstrapCapability(os: ios16, activeHostAppsOnDevice: Int.max, availableDiskBytes: 5, requiredDiskBytes: 500),
            now: now
        )
        if case .incompatible(let reasons) = incompat.status {
            try check(reasons.count >= 4, "incompatible device reports OS, cert, disk, and slot overflow without trapping")
        } else {
            throw TestFailure(message: "expected incompatible report")
        }
    }

    // MARK: - 3. Bootstrap Coordinator, Shared Ledger & Recovery Tests

    private static func testBootstrapCoordinatorAndRecovery(workDir: URL, ipaURL: URL) throws {
        let owner = Curve25519.Signing.PrivateKey()
        let publisher = Curve25519.Signing.PrivateKey()
        let (root, keys, release) = try makeRelease(ipaURL: ipaURL, owner: owner, publisher: publisher)
        let target = try InstallCompatibilityEvaluator.deriveTargetIdentity(from: release.manifest, mapping: defaultMapping()).get()
        let allIDs = target.bundles.map(\.identifier)
        let widgetID = hostID + ".LiveWidget"
        let fourIDs = allIDs.filter { $0 != widgetID }
        let rpBytes = try plistData(makeRPPairingDict(identifier: "RP-A"))
        let rpBytesCorrected = try plistData(makeRPPairingDict(identifier: "RP-B"))
        let rpMetaCorrected = try PairingRecordValidator.validate(data: rpBytesCorrected, os: ios27)
        let signer = UpdateSigner(team: team, certificateSerial: "CERT1", hasPrivateKey: true, expiresAt: now.addingTimeInterval(86_400))
        let qualified = Set([QualifiedOSBuild(major: 27, minor: 0, patch: 0, build: "24A100")])
        let expCap = BootstrapCapability(
            os: ios27, osBuild: "24A100", qualifiedOnDevicePairingBuilds: qualified, hasUserConsentedTerminal: true,
            availableDiskBytes: 500_000_000, requiredDiskBytes: 100_000
        )
        let goodVerifier = MockPairingVerifier(actualUDID: udid, authenticated: true, connected: true)
        let wrongDeviceVerifier = MockPairingVerifier(actualUDID: "OTHER-DEVICE", authenticated: true, connected: true)

        // Scenario A: Reachable .onDeviceLoopbackPairing end-to-end + immutable receipt + thrown install ->
        //             verify abandon/begin/relabel refused, pairing corrected -> settle without reinstall!
        let dirA = workDir.appendingPathComponent("bootA-\(UUID().uuidString)")
        let ledgerDirA = workDir.appendingPathComponent("ledgerA-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ledgerDirA, withIntermediateDirectories: true)
        let ledgerA = try AccountLedger(folder: ledgerDirA)

        var regCalls = 0
        var installCalls = 0
        let adaptersA = BootstrapAdapters(
            registerAppID: { _ in regCalls += 1 },
            stagePackage: { _, _, expected in expected },
            installPackage: { _ in installCalls += 1; struct Dropped: Error {}; throw Dropped() },
            currentBootID: { "BOOT-1" }
        )

        let fourPortal = PortalSnapshot(team: team, takenAt: now, isComplete: true, identifiers: fourIDs, remaining: 1)
        let later = now.addingTimeInterval(30)
        let fivePortal = PortalSnapshot(team: team, takenAt: later, isComplete: true, identifiers: allIDs, remaining: 0)
        let newBootLaunch = LaunchEvidence(boot: "BOOT-2", identity: target, dataReady: true)

        do {
            let jA = try BootstrapJournal(folder: dirA, ledger: ledgerA, root: root, channel: "beta", os: ios27)
            try jA.adopt(keys)

            let reportA = try jA.begin(release: release, packageURL: ipaURL, mapping: defaultMapping(), expectedDeviceUDID: udid, signer: signer, portal: fourPortal, capability: expCap, confirmedRegistrations: [widgetID], at: now)
            try check(reportA.selectedMethod == .onDeviceLoopbackPairing, "onDeviceLoopbackPairing is reachable end-to-end in BootstrapJournal")
            try check(jA.next == .acquirePairing, "must acquire and verify pairing before any mutation")

            // Wrong-device pairing rejected pre-dispatch (0 registrations/installs).
            try expectThrows(BootstrapError.pairingDeviceMismatch, "wrong-device pairing rejected pre-dispatch") {
                _ = try jA.acquireAndVerifyPairing(data: rpBytes, verifier: wrongDeviceVerifier, at: now)
            }
            try check(regCalls == 0 && installCalls == 0, "no mutation occurs before pairing authenticates device")

            _ = try jA.acquireAndVerifyPairing(data: rpBytes, verifier: goodVerifier, at: now)
            try check(jA.next == .register(widgetID), "authenticated pairing unlocks missing App ID registration")

            // Register, verify equal timestamp fails, then settle on strictly-newer snapshot.
            try jA.registerNext(at: now, signer: signer, portal: fourPortal, adapters: adaptersA)
            try check(regCalls == 1 && jA.next == .checkRegistration(widgetID), "registration stays .unknown until fresh portal confirms")
            try expectThrows(BootstrapError.portalUnusable, "equal-timestamp portal cannot settle open request") {
                _ = try jA.checkRegistrations(portal: fourPortal, at: now)
            }
            _ = try jA.checkRegistrations(portal: fivePortal, at: later)
            try check(jA.next == .stage, "strictly-newer portal settles registration and advances to stage")

            // Stage binds immutable receipt; tampered receipt refused!
            let badStageAdapters = BootstrapAdapters(
                registerAppID: { _ in },
                stagePackage: { _, _, expected in
                    StagedArtifactReceipt(stagingID: expected.stagingID, attemptID: UUID(), deviceUDID: udid, variant: expected.variant, artifactSize: expected.artifactSize, artifactSHA256: expected.artifactSHA256, signerTeam: expected.signerTeam, certificateSerial: expected.certificateSerial)
                },
                installPackage: { _ in nil },
                currentBootID: { "BOOT-1" }
            )
            try expectThrows(BootstrapError.stagedReceiptMismatch, "mismatched staged receipt refused") {
                _ = try jA.stage(packageURL: ipaURL, signer: signer, portal: fivePortal, at: later, adapters: badStageAdapters)
            }

            let receipt = try jA.stage(packageURL: ipaURL, signer: signer, portal: fivePortal, at: later, adapters: adaptersA)
            try check(receipt.artifactSHA256 == release.manifest.artifact.sha256 && receipt.certificateSerial == "CERT1", "immutable receipt bound to artifact SHA-256 and cert serial")

            // Different signer cert refused at install!
            let otherSigner = UpdateSigner(team: team, certificateSerial: "CERT2", hasPrivateKey: true, expiresAt: now.addingTimeInterval(86_400))
            try expectThrows(BootstrapError.signerMismatch, "mismatched signer certificate refused before install") {
                try jA.install(signer: otherSigner, portal: fivePortal, at: later, adapters: adaptersA)
            }

            // Thrown installer preserves installDispatched = true & installBoot = "BOOT-1".
            try expectThrows(BootstrapError.ambiguousResult, "thrown installer surfaces ambiguousResult") {
                try jA.install(signer: signer, portal: fivePortal, at: later, adapters: adaptersA)
            }
            try check(installCalls == 1 && jA.attempt?.installDispatched == true && jA.attempt?.installBoot == "BOOT-1", "thrown installer preserves durable dispatch state and boot ID")

            // Relabeling as pre-dispatch / cert / wrong boot refused.
            try expectThrows(BootstrapError.wrongPhase, "cannot relabel unknown install as preDispatchCancelled") {
                try jA.recordRecovery(.preDispatchCancelled)
            }
            try expectThrows(BootstrapError.wrongPhase, "cannot relabel unknown install as certificateExpired") {
                try jA.recordRecovery(.certificateExpired)
            }
            try expectThrows(BootstrapError.wrongPhase, "cannot abandon after unknown install") {
                try jA.abandon()
            }
            try expectThrows(BootstrapError.activeAttempt, "cannot start new begin after unknown install") {
                _ = try jA.begin(release: release, packageURL: ipaURL, mapping: defaultMapping(), expectedDeviceUDID: udid, signer: signer, portal: fivePortal, capability: expCap, at: later)
            }

            // Successful new-boot identity + failed pairing records .pairingMismatch WITHOUT erasing installBoot or allowing abandon!
            let badHandoff = PairingHandoffEvidence(protocolType: .rppairing, rawDigest: "bad", canonicalFingerprint: "bad", deviceUDID: udid, minimuxerConnected: true)
            try expectThrows(BootstrapError.evidenceDoesNotMatch, "failed pairing handoff refused") {
                try jA.confirmInstalled(launch: newBootLaunch, pairingHandoff: badHandoff)
            }
            try check(jA.attempt?.installBoot == "BOOT-1" && jA.attempt?.installDispatched == true && jA.next == .recover(.pairingMismatch), "pairing failure keeps original installBoot intact")
            try expectThrows(BootstrapError.wrongPhase, "abandon STILL refused after pairing failure post-install") {
                try jA.abandon()
            }
        }

        // Reopen journal from disk (after jA released flock), update corrected pairing, settle WITHOUT reinstalling!
        let jAReopen = try BootstrapJournal(folder: dirA, ledger: ledgerA, root: root, channel: "beta", os: ios27)
        try check(jAReopen.attempt?.installBoot == "BOOT-1" && jAReopen.attempt?.installDispatched == true, "reopened journal preserves dispatch state")
        _ = try jAReopen.updatePairingAfterCorrection(data: rpBytesCorrected, verifier: goodVerifier)
        let correctedHandoff = PairingHandoffEvidence(
            protocolType: .rppairing,
            rawDigest: rpMetaCorrected.rawDigest,
            canonicalFingerprint: rpMetaCorrected.canonicalFingerprint,
            deviceUDID: udid,
            minimuxerConnected: true
        )
        try jAReopen.confirmInstalled(launch: newBootLaunch, pairingHandoff: correctedHandoff)
        try check(jAReopen.attempt?.phase == .installed && installCalls == 1, "corrected pairing settles installed state with ZERO reinstall")

        // Scenario B: Shared AccountLedger (PR #35) blocks bootstrap on an .unknown App ID request sent by .update flow.
        let dirB = workDir.appendingPathComponent("bootB-\(UUID().uuidString)")
        let ledgerDirB = workDir.appendingPathComponent("ledgerB-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ledgerDirB, withIntermediateDirectories: true)
        let ledgerB = try AccountLedger(folder: ledgerDirB)
        let uAttemptB = UUID()
        try ledgerB.begin(.update, uAttemptB, release.accepted, team: team, identifiers: [widgetID])
        struct UpdateDrop: Error {}
        do {
            _ = try ledgerB.register(widgetID, for: .update, uAttemptB, team: team, wanted: [widgetID], at: now, fourPortal) { _ in
                throw UpdateDrop()
            }
        } catch is UpdateDrop {}
        let jB = try BootstrapJournal(folder: dirB, ledger: ledgerB, root: root, channel: "beta", os: ios27)
        try jB.adopt(keys)
        try expectThrows(BootstrapError.compatibilityRefused, "shared AccountLedger cross-flow .unknown request blocks bootstrap begin") {
            _ = try jB.begin(release: release, packageURL: ipaURL, mapping: defaultMapping(), expectedDeviceUDID: udid, signer: signer, portal: fourPortal, capability: expCap, confirmedRegistrations: [widgetID], at: now)
        }

        // Scenario C: Shared AccountLedger (0299939) refuses older bootstrap release after .update accepts newer sequence!
        let dirC = workDir.appendingPathComponent("bootC-\(UUID().uuidString)")
        let ledgerDirC = workDir.appendingPathComponent("ledgerC-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ledgerDirC, withIntermediateDirectories: true)
        let ledgerC = try AccountLedger(folder: ledgerDirC)
        let jC = try BootstrapJournal(folder: dirC, ledger: ledgerC, root: root, channel: "beta", os: ios27)
        try jC.adopt(keys)
        _ = try jC.begin(release: release, packageURL: ipaURL, mapping: defaultMapping(), expectedDeviceUDID: udid, signer: signer, portal: fourPortal, capability: expCap, confirmedRegistrations: [widgetID], at: now)
        let newerAccepted = AcceptedRelease(sequence: release.manifest.sequence + 1, digest: String(repeating: "f", count: 64), publisher: release.publisher)
        try ledgerC.begin(.update, UUID(), newerAccepted, team: team, identifiers: [])
        try expectThrows(BootstrapError.staleRelease, "newer release accepted by .update blocks older bootstrap pairing step") {
            _ = try jC.acquireAndVerifyPairing(data: rpBytes, verifier: goodVerifier, at: now)
        }

        // Scenario D: Earlier .update plan holds the last free App ID slot (via reservations(besides:)); .bootstrap cannot take it until .update releases.
        let dirD = workDir.appendingPathComponent("bootD-\(UUID().uuidString)")
        let ledgerDirD = workDir.appendingPathComponent("ledgerD-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ledgerDirD, withIntermediateDirectories: true)
        let ledgerD = try AccountLedger(folder: ledgerDirD)
        let uPlanD = UUID()
        let otherAppID = "com.other.reserved"
        try ledgerD.begin(.update, uPlanD, release.accepted, team: team, identifiers: [otherAppID])
        let jD = try BootstrapJournal(folder: dirD, ledger: ledgerD, root: root, channel: "beta", os: ios27)
        try jD.adopt(keys)
        try expectThrows(BootstrapError.compatibilityRefused, "earlier .update plan reserves the last remaining App ID slot via reservations(besides:)") {
            _ = try jD.begin(release: release, packageURL: ipaURL, mapping: defaultMapping(), expectedDeviceUDID: udid, signer: signer, portal: fourPortal, capability: expCap, confirmedRegistrations: [widgetID], at: now)
        }
        try ledgerD.keepPlan(of: .update, only: nil)
        _ = try jD.begin(release: release, packageURL: ipaURL, mapping: defaultMapping(), expectedDeviceUDID: udid, signer: signer, portal: fourPortal, capability: expCap, confirmedRegistrations: [widgetID], at: now)
        _ = try jD.acquireAndVerifyPairing(data: rpBytes, verifier: goodVerifier, at: now)
        var dReg = 0
        let dAdapters = BootstrapAdapters(
            registerAppID: { _ in dReg += 1 },
            stagePackage: { _, _, expected in expected },
            installPackage: { _ in true },
            currentBootID: { "BOOT-1" }
        )
        try jD.registerNext(at: now, signer: signer, portal: fourPortal, adapters: dAdapters)
        try check(dReg == 1 && jD.next == .checkRegistration(widgetID), "bootstrap registers widget once .update plan releases slot")

        // Scenario E: PR #36 narrow policy checks — default refusal of fallback, capability OS vs journal OS,
        // and explicit confirmation of App ID registrations before dispatch.
        let dirE = workDir.appendingPathComponent("bootE-\(UUID().uuidString)")
        let ledgerDirE = workDir.appendingPathComponent("ledgerE-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ledgerDirE, withIntermediateDirectories: true)
        let ledgerE = try AccountLedger(folder: ledgerDirE)
        let jE = try BootstrapJournal(folder: dirE, ledger: ledgerE, root: root, channel: "beta", os: ios27)
        try jE.adopt(keys)

        let noQualCap = BootstrapCapability(os: ios27, osBuild: nil, qualifiedOnDevicePairingBuilds: [], hasUserConsentedTerminal: true, availableDiskBytes: 500_000_000, requiredDiskBytes: 100_000)
        try expectThrows(BootstrapError.compatibilityRefused, "fallback refused by default even with no qualified on-device builds") {
            _ = try jE.begin(release: release, packageURL: ipaURL, mapping: defaultMapping(), expectedDeviceUDID: udid, signer: signer, portal: fourPortal, capability: noQualCap, confirmedRegistrations: [widgetID], allowFallbackMethod: false, at: now)
        }

        let mismatchedOSCap = BootstrapCapability(os: OperatingSystemVersion(majorVersion: 27, minorVersion: 1, patchVersion: 0), osBuild: "24A100", qualifiedOnDevicePairingBuilds: qualified, hasUserConsentedTerminal: true, availableDiskBytes: 500_000_000, requiredDiskBytes: 100_000)
        try expectThrows(BootstrapError.compatibilityRefused, "capability OS mismatch vs journal OS refused") {
            _ = try jE.begin(release: release, packageURL: ipaURL, mapping: defaultMapping(), expectedDeviceUDID: udid, signer: signer, portal: fourPortal, capability: mismatchedOSCap, confirmedRegistrations: [widgetID], at: now)
        }

        try expectThrows(BootstrapError.registrationsNotConfirmed, "empty confirmedRegistrations refused when widgetID is missing") {
            _ = try jE.begin(release: release, packageURL: ipaURL, mapping: defaultMapping(), expectedDeviceUDID: udid, signer: signer, portal: fourPortal, capability: expCap, confirmedRegistrations: [], at: now)
        }
        try expectThrows(BootstrapError.registrationsNotConfirmed, "extra unrequested confirmedRegistrations refused") {
            _ = try jE.begin(release: release, packageURL: ipaURL, mapping: defaultMapping(), expectedDeviceUDID: udid, signer: signer, portal: fourPortal, capability: expCap, confirmedRegistrations: [widgetID, "com.example.extra"], at: now)
        }

        let fallbackReport = try jE.begin(release: release, packageURL: ipaURL, mapping: defaultMapping(), expectedDeviceUDID: udid, signer: signer, portal: fourPortal, capability: noQualCap, confirmedRegistrations: [widgetID.uppercased()], allowFallbackMethod: true, at: now)
        try check(fallbackReport.selectedMethod == .computerAssistedFallback && jE.attempt?.confirmedRegistrations == [widgetID], "explicit fallback acceptance + case-insensitive confirmedRegistrations accepted")
    }

    // MARK: - 4. Secure Device-to-Device Transfer Tests (Commitment-Based Bilateral SAS)

    private static func testSecureDeviceTransfer() throws {
        let forbidden: [TransferPayloadKind] = [.appleCredentials, .anisetteData, .signingPrivateKey, .pairingSecret]
        for kind in forbidden {
            try expectThrows(TransferError.forbiddenPayloadKind(kind), "forbidden transfer kind \(kind.rawValue) refused") {
                _ = try TransferHeader(kind: kind, totalBytes: 10, payloadSHA256: String(repeating: "0", count: 64), createdAt: now, expiresAt: now.addingTimeInterval(60))
            }
        }

        // Out-of-range dates rejected without trapping.
        try expectThrows(TransferError.invalidTimestamp, "distantFuture rejected without trapping") {
            _ = try TransferHeader(kind: .nonSecretAppConfig, totalBytes: 10, payloadSHA256: String(repeating: "0", count: 64), createdAt: now, expiresAt: .distantFuture)
        }
        try expectThrows(TransferError.invalidTimestamp, "distantPast rejected without trapping") {
            _ = try TransferHeader(kind: .nonSecretAppConfig, totalBytes: 10, payloadSHA256: String(repeating: "0", count: 64), createdAt: .distantPast, expiresAt: now)
        }
        try expectThrows(TransferError.invalidTimestamp, "lifetime over 5 min rejected") {
            _ = try TransferHeader(kind: .nonSecretAppConfig, totalBytes: 10, payloadSHA256: String(repeating: "0", count: 64), createdAt: now, expiresAt: now.addingTimeInterval(301))
        }

        // Secret-bearing content disguised as nonSecretAppConfig refused by validator.
        let disguisedSecret = Data("{\"hello\":\"ok\",\"extra\":\"Authorization: Bearer xyz\"}".utf8)
        try expectThrows(TransferError.forbiddenPayloadContent, "disguised Bearer secret refused") {
            try TransferPayloadValidator.validate(payload: disguisedSecret, kind: .nonSecretAppConfig)
        }
        let disguisedPairing = Data("{\"note\":\"RootPrivateKey\"}".utf8)
        try expectThrows(TransferError.forbiddenPayloadContent, "disguised pairing key refused") {
            try TransferPayloadValidator.validate(payload: disguisedPairing, kind: .nonSecretAppConfig)
        }

        // Multi-chunk bilateral commitment-based SAS happy path (fake encrypted backup envelope > 64 KiB).
        let payload = Data((0..<(TransferHeader.maxChunkBytes + 512)).map { UInt8($0 % 251) })
        let digest = updateHex(SHA256.hash(data: payload))
        let header = try TransferHeader(kind: .encryptedBackupBundle, totalBytes: payload.count, payloadSHA256: digest, createdAt: now, expiresAt: now.addingTimeInterval(120))
        let limiter = TransferRateLimiter(maxFailures: 3, cooldownSeconds: 60)

        let sender = try SecureTransferSession(role: .sender, header: header, rateLimiter: limiter)
        let receiver = try SecureTransferSession(role: .receiver, rateLimiter: limiter)

        let offer = try sender.makeOffer(at: now)
        let response = try receiver.acceptOffer(offer, at: now)
        let reveal = try sender.acceptResponseAndReveal(response, at: now)
        try receiver.acceptReveal(reveal, at: now)
        try check(sender.sasCode != nil && sender.sasCode == receiver.sasCode && sender.sasCode!.count == 6, "both peers derive identical 6-digit SAS after commitment reveal")

        // Local confirmation ALONE must NOT allow sealing or opening chunks.
        let sConfirm = try sender.confirmLocalSAS(sender.sasCode!, at: now)
        try expectThrows(TransferError.peerNotConfirmed, "sender alone cannot seal before receiver confirms") {
            _ = try sender.sealChunks(for: payload, at: now)
        }
        let rConfirm = try receiver.confirmLocalSAS(receiver.sasCode!, at: now)
        try check(sender.state == .awaitingPeerConfirmation && receiver.state == .awaitingPeerConfirmation, "both wait for peer confirmation MAC")
        let dummyFrame = TransferFrame(sessionID: header.sessionID, chunkIndex: 0, totalChunks: 2, isFinal: false, ciphertextCombined: Data(repeating: 0, count: 32))
        try expectThrows(TransferError.peerNotConfirmed, "receiver alone cannot open chunks before sender confirms") {
            try receiver.openChunk(dummyFrame, at: now)
        }

        // Exchange bilateral transcript-bound confirmation MACs.
        try sender.acceptPeerConfirmation(rConfirm, at: now)
        try receiver.acceptPeerConfirmation(sConfirm, at: now)
        try check(sender.state == .ready && receiver.state == .ready, "mutual confirmation unlocks ready state")

        let frames = try sender.sealChunks(for: payload, at: now)
        try expectThrows(TransferError.outOfOrderChunk(expected: 0, received: 1), "out-of-order chunk rejected") {
            try receiver.openChunk(frames[1], at: now)
        }
        try receiver.openChunk(frames[0], at: now)
        try expectThrows(TransferError.incompleteTransfer, "truncated finalize rejected") {
            _ = try receiver.finalize(at: now)
        }
        try receiver.openChunk(frames[1], at: now)
        let received = try receiver.finalize(at: now)
        try check(received == payload, "receiver reconstructs exact authenticated payload")

        // Tampered reveal fails commitment check and closes session.
        let sBad = try SecureTransferSession(role: .sender, header: header)
        let rBad = try SecureTransferSession(role: .receiver)
        let badResp = try rBad.acceptOffer(try sBad.makeOffer(at: now), at: now)
        let goodReveal = try sBad.acceptResponseAndReveal(badResp, at: now)
        let tamperedReveal = TransferReveal(sessionID: goodReveal.sessionID, senderPublicKey: goodReveal.senderPublicKey, senderNonce: Data(repeating: 0xEE, count: 32))
        try expectThrows(TransferError.commitmentMismatch, "tampered reveal fails commitment check") {
            try rBad.acceptReveal(tamperedReveal, at: now)
        }
        try check(rBad.state == .closed, "failed commitment closes receiver session")

        // Rate limiter locks out after 3 consecutive failures.
        let rl = TransferRateLimiter(maxFailures: 3, cooldownSeconds: 60)
        for _ in 0..<3 {
            let sFail = try SecureTransferSession(role: .sender, header: header, rateLimiter: rl)
            let rFail = try SecureTransferSession(role: .receiver, rateLimiter: rl)
            let resp = try rFail.acceptOffer(try sFail.makeOffer(at: now), at: now)
            let rev = try sFail.acceptResponseAndReveal(resp, at: now)
            try rFail.acceptReveal(rev, at: now)
            let wrong = (rFail.sasCode == "000000") ? "111111" : "000000"
            try expectThrows(TransferError.sasMismatch, "wrong SAS triggers failure counter") {
                _ = try rFail.confirmLocalSAS(wrong, at: now)
            }
        }
        try expectThrows(TransferError.rateLimited, "rate limiter blocks 4th attempt during cooldown") {
            let sLock = try SecureTransferSession(role: .sender, header: header, rateLimiter: rl)
            _ = try sLock.makeOffer(at: now)
        }
        // Fresh session succeeds after cooldown expires.
        let sAfter = try SecureTransferSession(role: .sender, header: header, rateLimiter: rl)
        let rAfter = try SecureTransferSession(role: .receiver, rateLimiter: rl)
        let afterTime = now.addingTimeInterval(61)
        let respAfter = try rAfter.acceptOffer(try sAfter.makeOffer(at: afterTime), at: afterTime)
        try rAfter.acceptReveal(try sAfter.acceptResponseAndReveal(respAfter, at: afterTime), at: afterTime)
        try check(sAfter.sasCode == rAfter.sasCode, "fresh session restarts cleanly after cooldown")
    }
}
