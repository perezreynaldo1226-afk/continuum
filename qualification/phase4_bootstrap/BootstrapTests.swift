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
struct BootstrapTests {
    static let now = Date(timeIntervalSince1970: 2_000_000_000)
    static let ios27 = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
    static let ios16 = OperatingSystemVersion(majorVersion: 16, minorVersion: 6, patchVersion: 0)
    static let hostID = "com.example.continuum"
    static let team = "TEAM123456"
    static let udid = "00008120-0011223344556677"

    static func main() throws {
        let args = CommandLine.arguments
        guard args.count >= 3 else {
            throw TestFailure(message: "usage: bootstrap-tests <work-dir> <fixture-ipa>")
        }
        let workDir = URL(fileURLWithPath: args[1], isDirectory: true)
        let ipaURL = URL(fileURLWithPath: args[2])

        try testPairingValidation(workDir: workDir)
        try testCompatibilitySelection()
        try testBootstrapCoordinatorAndRecovery(workDir: workDir, ipaURL: ipaURL)
        try testRepair(workDir: workDir, ipaURL: ipaURL)
        print("All Phase 4 bootstrap, pairing, recovery and repair tests passed.")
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
            otherCopyIdentifiers: [],
            entitlements: Dictionary(uniqueKeysWithValues: [UpdateRole.host, .liveProcess, .share, .launchApp, .widget].map { ($0, ["keychain-access-groups=\(team).*"]) })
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

        // Exact OS build mismatch falls back honestly.
        let qualified = Set([QualifiedOSBuild(major: 27, minor: 0, patch: 0, build: "24A100")])
        let wrongBuild = InstallCompatibilityEvaluator.evaluate(
            release: release, mapping: defaultMapping(), signer: signer, portal: portal, pendingRequests: [],
            capability: BootstrapCapability(
                os: ios27, osBuild: "24A101", qualifiedOnDevicePairingBuilds: qualified, hasUserConsentedTerminal: true,
                availableDiskBytes: 500_000_000, requiredDiskBytes: 100_000_000
            ),
            now: now
        )
        try check(wrongBuild.selectedMethod == .computerAssistedFallback, "unqualified OS build falls back to computer-assisted setup")

        // A build that is missing on either side is not qualified, and a computer is never the silent result.
        for (approved, actual) in [("24A100", nil), ("24A100", ""), ("24A100", "  "), ("", "24A100"), (" ", " "), ("", nil), ("", "")] as [(String, String?)] {
            let unknown = InstallCompatibilityEvaluator.evaluate(
                release: release, mapping: defaultMapping(), signer: signer, portal: portal, pendingRequests: [],
                capability: BootstrapCapability(
                    os: ios27, osBuild: actual, qualifiedOnDevicePairingBuilds: [QualifiedOSBuild(major: 27, minor: 0, patch: 0, build: approved)],
                    hasUserConsentedTerminal: true, availableDiskBytes: 500_000_000, requiredDiskBytes: 100_000_000
                ),
                now: now
            )
            guard case .compatibleWithFallback(method: .computerAssistedFallback, _) = unknown.status else { throw TestFailure(message: "FAIL: build \(approved) and \(actual ?? "none")") }
        }
        print("PASS: a missing OS build is never qualified")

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

    // MARK: - 3. Installation, Shared Ledger & Recovery Tests

    static let build = "24A100"
    static let allIDs = [hostID, hostID + ".LiveProcess", hostID + ".ShareExtension", hostID + ".LaunchAppExtension", hostID + ".LiveWidget"]
    static let widgetID = hostID + ".LiveWidget"
    static let day: TimeInterval = 86_400
    struct Dropped: Error {}

    /// One phone, one account and one pairing, with everything that can go wrong set by hand.
    final class World {
        let root: UpdateRoot, keys: PublisherKeys, release: VerifiedRelease
        let owner = Curve25519.Signing.PrivateKey(), publisher = Curve25519.Signing.PrivateKey()
        let ipa: URL, folder: URL
        var ledger: AccountLedger
        var journal: BootstrapJournal!
        var time = now
        var os = ios27
        var osBuild: String? = build
        var target: CopyIdentity
        var pairing: Data
        // The phone.
        var phone = udid
        var boot = "BOOT-1"
        var apps: Set<String> = ["com.other.app"]
        var copies: [DeviceCopy] = []
        var isComplete = true
        // The account.
        var ids: Set<String>
        var remaining: Int? = 1
        var certificate = certificate("CERT1")
        var serials = ["CERT1", "CERT2"]
        // The work.
        var asked: [String] = []
        var installs = 0
        var answers: () throws -> Bool? = { true }
        var asks: () throws -> Void = {}
        var signedBy: CertificateIdentity?
        var signedGroups: Set<String> = ["group.com.SideStore.SideStore"]
        var profileUntil: TimeInterval = 7 * day
        var uploaded: UploadReading?
        var spoils: (URL) -> Void = { _ in }

        init(_ workDir: URL, _ ipa: URL) throws {
            self.ipa = ipa
            folder = workDir.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            (root, keys, release) = try makeRelease(ipaURL: ipa, owner: owner, publisher: publisher)
            ledger = try AccountLedger(folder: folder)
            target = try InstallCompatibilityEvaluator.deriveTargetIdentity(from: release.manifest, mapping: defaultMapping()).get()
            pairing = try plistData(makeRPPairingDict(identifier: "RP-A"))
            ids = Set(allIDs).subtracting([widgetID])
            try open()
            try journal.adopt(keys)
        }

        static func certificate(_ serial: String, key: String? = "key", until: TimeInterval = 100 * day) -> SigningCertificate {
            .init(team: team, serial: serial, fingerprint: serial + "-print", validFrom: now.addingTimeInterval(-day), expiresAt: now.addingTimeInterval(until),
                  publicKey: "key", privateKeyMatch: key)
        }

        // As after a crash or restart of whatever runs this.
        func open() throws {
            journal = nil
            journal = try BootstrapJournal(folder: folder.appendingPathComponent("boot"), ledger: ledger, root: root, channel: "beta", os: os, osBuild: osBuild)
        }

        var capability: BootstrapCapability {
            BootstrapCapability(os: os, osBuild: osBuild, qualifiedOnDevicePairingBuilds: [QualifiedOSBuild(major: 27, minor: 0, patch: 0, build: build)],
                                hasUserConsentedTerminal: true, availableDiskBytes: 500_000_000, requiredDiskBytes: 100_000)
        }
        var portal: PortalSnapshot { .init(team: team, takenAt: time, isComplete: true, identifiers: ids.sorted(), remaining: remaining) }
        var account: CertificateSnapshot { .init(team: team, takenAt: time, isComplete: true, serials: serials) }
        var digest: String { updateHex(SHA256.hash(data: pairing)) }
        var device: DeviceReading {
            .init(udid: phone, pairingDigest: digest, boot: boot, osVersion: BootstrapJournal.text(os), osBuild: osBuild, takenAt: time, isComplete: isComplete,
                  identifiers: apps.union(copies.flatMap { $0.identity.bundles.map(\.identifier) }), copies: copies)
        }
        func profiles() -> [ProfileEvidence] {
            target.bundles.map {
                .init(team: team, identifier: $0.identifier, certificates: [certificate.fingerprint], hasThisDevice: true, expiresAt: now.addingTimeInterval(profileUntil),
                      appGroups: $0.appGroups, entitlements: ["keychain-access-groups=\(team).*", "get-task-allow=true"])
            }
        }
        var evidence: BootstrapEvidence { .init(device: device, portal: portal, certificate: certificate, account: account, profiles: profiles()) }
        var adapters: BootstrapAdapters {
            BootstrapAdapters(
                registerAppID: { [self] name in
                    asked.append(name)
                    try asks()
                    ids.insert(name)
                },
                sign: { _, from, to in try UpdateFile.write(Data("signed ".utf8) + Data(contentsOf: from), to: to) },
                readSigned: { [self] url in
                    defer { spoils(url) }
                    let by = signedBy ?? certificate.identity
                    return .init(bundles: target.bundles.map { .init(identifier: $0.identifier, certificate: by, appGroups: signedGroups, entitlements: ["keychain-access-groups=\(team).*"]) },
                                 profiles: profiles())
                },
                upload: { [self] _, url in
                    let data = try Data(contentsOf: url)
                    uploaded = .init(deviceUDID: phone, size: data.count, sha256: updateHex(SHA256.hash(data: data)))
                },
                readUpload: { [self] _ in
                    guard let uploaded else { throw Dropped() }
                    return uploaded
                },
                installPackage: { [self] _ in
                    installs += 1
                    return try answers()
                }
            )
        }

        func copy(_ identity: CopyIdentity? = nil, by certificate: SigningCertificate? = nil, until: TimeInterval = 7 * day) -> DeviceCopy {
            let certificate = certificate ?? self.certificate, identity = identity ?? target
            return .init(variant: .primary, identity: identity, certificate: .init(identity: certificate.identity, expiresAt: certificate.expiresAt),
                         entitlements: Dictionary(uniqueKeysWithValues: identity.bundles.map { ($0.identifier, ["keychain-access-groups=\(team).*"]) }),
                         profileExpiresAt: now.addingTimeInterval(until))
        }

        @discardableResult
        func begin(_ confirmed: Set<BootstrapConfirmation>? = nil, mapping: BootstrapIdentityMapping = defaultMapping()) throws -> InstallCompatibilityReport {
            let asks = try confirmed ?? journal.preview(release: release, mapping: mapping, certificate: certificate, portal: portal, capability: capability, at: time).confirmations
            return try journal.begin(release: release, packageURL: ipa, mapping: mapping, expectedDeviceUDID: udid, certificate: certificate, account: account,
                                     portal: portal, capability: capability, confirmed: asks, at: time)
        }
        func previewRepair(backup: URL? = nil, host: String = hostID) throws -> Set<BootstrapConfirmation> {
            try journal.previewRepair(release: release, hostIdentifier: host, device: device, certificate: certificate, account: account, portal: portal,
                                      capability: capability, backup: backup, at: time).confirmations
        }
        func repair(_ confirmed: Set<BootstrapConfirmation>? = nil, backup: URL? = nil) throws {
            let asks = try confirmed ?? previewRepair(backup: backup)
            _ = try journal.beginRepair(release: release, packageURL: ipa, hostIdentifier: hostID, device: device, certificate: certificate, account: account,
                                        portal: portal, capability: capability, backup: backup, confirmed: asks, at: time)
        }
        func pair(_ device: String = udid, connected: Bool = true) throws {
            _ = try journal.acquireAndVerifyPairing(data: pairing, verifier: MockPairingVerifier(actualUDID: device, authenticated: true, connected: connected), at: time)
        }
        // Every App ID, one look at the account after each.
        func register() throws {
            while case .register = journal.next {
                try journal.registerNext(evidence, at: time, adapters: adapters)
                time += 30
                _ = try journal.checkRegistrations(portal: portal, at: time)
            }
        }
        func stage() throws { try journal.stage(packageURL: ipa, evidence, at: time, adapters: adapters) }
        func install() throws { try journal.install(evidence, at: time, adapters: adapters) }
        func ready() throws {
            try pair()
            try register()
            try stage()
        }
        func launch(_ identity: CopyIdentity? = nil, by certificate: CertificateIdentity? = nil, dataReady: Bool = true) -> LaunchEvidence {
            .init(boot: boot, identity: identity ?? target, dataReady: dataReady, certificate: certificate ?? self.certificate.identity)
        }
        func handoff() throws -> PairingHandoffEvidence {
            let found = try PairingRecordValidator.validate(data: pairing, os: ios27)
            return .init(protocolType: .rppairing, rawDigest: found.rawDigest, canonicalFingerprint: found.canonicalFingerprint, deviceUDID: udid, minimuxerConnected: true)
        }
        func confirm() throws { try journal.confirmInstalled(launch: launch(), device: device, pairingHandoff: handoff(), at: time) }
        var stagedFiles: [String] { get throws { try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("boot/staged").path).sorted() } }
    }

    private static func testBootstrapCoordinatorAndRecovery(workDir: URL, ipaURL: URL) throws {
        func world() throws -> World { try World(workDir, ipaURL) }

        // On-device pairing end to end, with an installer that never answers and a pairing that has to be corrected.
        var w = try world()
        let report = try w.begin()
        try check(report.selectedMethod == .onDeviceLoopbackPairing, "onDeviceLoopbackPairing is reachable end-to-end in BootstrapJournal")
        try check(w.journal.next == .acquirePairing, "must acquire and verify pairing before any mutation")
        try expectThrows(BootstrapError.pairingRequired, "no App ID before the pairing") { try w.journal.registerNext(w.evidence, at: w.time, adapters: w.adapters) }
        try expectThrows(BootstrapError.pairingRequired, "no signing before the pairing") { try w.stage() }
        try expectThrows(BootstrapError.pairingDeviceMismatch, "wrong-device pairing rejected pre-dispatch") { try w.pair("OTHER-DEVICE") }
        try expectThrows(BootstrapError.pairingDeviceMismatch, "a pairing that does not connect is refused") { try w.pair(connected: false) }
        try check(w.asked.isEmpty && w.installs == 0, "no mutation occurs before pairing authenticates device")
        try w.pair()
        try check(w.journal.next == .register(widgetID), "authenticated pairing unlocks missing App ID registration")
        try w.journal.registerNext(w.evidence, at: w.time, adapters: w.adapters)
        try check(w.asked == [widgetID] && w.journal.next == .checkRegistration(widgetID), "registration stays .unknown until fresh portal confirms")
        try expectThrows(BootstrapError.portalUnusable, "equal-timestamp portal cannot settle open request") { _ = try w.journal.checkRegistrations(portal: w.portal, at: w.time) }
        w.time += 30
        _ = try w.journal.checkRegistrations(portal: w.portal, at: w.time)
        try check(w.journal.next == .stage, "strictly-newer portal settles registration and advances to stage")
        w.remaining = 0

        // The upload is read back from the phone, and the signatures from the file.
        let good = w.adapters
        for (name, wrong) in [("another phone", UploadReading(deviceUDID: "OTHER", size: 1, sha256: "")), ("another file", UploadReading(deviceUDID: udid, size: 1, sha256: "0"))] {
            let bad = BootstrapAdapters(registerAppID: good.registerAppID, sign: good.sign, readSigned: good.readSigned, upload: good.upload, readUpload: { _ in wrong }, installPackage: good.installPackage)
            try expectThrows(BootstrapError.stagedReceiptMismatch, "mismatched upload refused: " + name) { try w.journal.stage(packageURL: ipaURL, w.evidence, at: w.time, adapters: bad) }
        }
        let first = try w.stagedFiles
        let receipt = try w.journal.stage(packageURL: ipaURL, w.evidence, at: w.time, adapters: w.adapters)
        try check(receipt.artifactSHA256 == w.release.manifest.artifact.sha256 && receipt.certificate == w.certificate.identity && receipt.signedSHA256 == w.uploaded?.sha256
            && receipt.pairingDigest == w.digest && receipt.deviceUDID == udid, "receipt bound to release, signed file, certificate, pairing and phone")
        try check(w.stagedFiles.count == 2 && Set(w.stagedFiles).isDisjoint(with: first), "only the last try is kept on disk")

        // What was staged is checked again before the installer is asked.
        w.certificate = World.certificate("CERT2")
        try expectThrows(BootstrapError.signerMismatch, "mismatched signer certificate refused before install") { try w.install() }
        w.certificate = World.certificate("CERT1")
        w.phone = "OTHER"
        try expectThrows(BootstrapError.deviceUnusable, "another phone") { try w.install() }
        w.phone = udid
        w.isComplete = false
        try expectThrows(BootstrapError.deviceUnusable, "half a list of apps") { try w.install() }
        w.isComplete = true
        w.apps.insert(hostID.uppercased())
        try expectThrows(BootstrapError.alreadyInstalled, "installed by something else in the meantime") { try w.install() }
        w.apps.remove(hostID.uppercased())
        w.boot = " "
        try expectThrows(BootstrapError.noBootSession, "no boot session") { try w.install() }
        w.boot = "BOOT-1"
        let uploaded = w.uploaded
        w.uploaded = .init(deviceUDID: udid, size: 1, sha256: "0")
        try expectThrows(BootstrapError.stagedReceiptMismatch, "an upload that changed on the phone") { try w.install() }
        w.uploaded = uploaded
        let signedFile = w.folder.appendingPathComponent("boot/staged/\(receipt.stagingID.uuidString).signed.ipa")
        let bytes = try Data(contentsOf: signedFile)
        try UpdateFile.write(Data("x".utf8), to: signedFile)
        try expectThrows(BootstrapError.stagedReceiptMismatch, "a signed package that changed here") { try w.install() }
        w.uploaded = .init(deviceUDID: udid, size: 1, sha256: updateHex(SHA256.hash(data: Data("x".utf8))))
        try expectThrows(BootstrapError.stagedReceiptMismatch, "changed here and on the phone in the same way") { try w.install() }
        w.uploaded = uploaded
        try UpdateFile.write(bytes, to: signedFile)
        try check(w.installs == 0 && w.journal.attempt?.installDispatched == false, "the installer was not asked")

        // Thrown installer preserves installDispatched = true & installBoot = "BOOT-1".
        w.answers = { throw Dropped() }
        try expectThrows(BootstrapError.ambiguousResult, "thrown installer surfaces ambiguousResult") { try w.install() }
        try check(w.installs == 1 && w.journal.attempt?.installDispatched == true && w.journal.attempt?.installBoot == "BOOT-1", "thrown installer preserves durable dispatch state and boot ID")
        try expectThrows(BootstrapError.wrongPhase, "asked only once") { try w.install() }
        try expectThrows(BootstrapError.wrongPhase, "cannot relabel unknown install as preDispatchCancelled") { try w.journal.recordRecovery(.preDispatchCancelled) }
        try expectThrows(BootstrapError.wrongPhase, "cannot relabel unknown install as certificateExpired") { try w.journal.recordRecovery(.certificateExpired) }
        try expectThrows(BootstrapError.wrongPhase, "cannot abandon after unknown install") { try w.journal.abandon() }
        try expectThrows(BootstrapError.activeAttempt, "cannot start new begin after unknown install") { try w.begin([]) }
        try expectThrows(BootstrapError.evidenceDoesNotMatch, "nothing installed proves nothing before a restart") { try w.journal.confirmNotInstalled(device: w.device, at: w.time) }
        w.copies = [w.copy()]
        try expectThrows(BootstrapError.evidenceDoesNotMatch, "installed proves nothing before a restart") { try w.confirm() }
        try expectThrows(BootstrapError.evidenceDoesNotMatch, "nor that it does not open") { try w.journal.confirmNeedsRepair(device: w.device, at: w.time) }

        // After the restart, the app and the phone both have to say so.
        w.boot = "BOOT-2"
        w.time += 60
        func refuses(_ name: String, launch: LaunchEvidence? = nil, _ change: () -> Void = {}) throws {
            change()
            try expectThrows(BootstrapError.evidenceDoesNotMatch, name) {
                try w.journal.confirmInstalled(launch: launch ?? w.launch(), device: w.device, pairingHandoff: w.handoff(), at: w.time)
            }
            w.copies = [w.copy()]
        }
        try refuses("signed by another certificate", launch: w.launch(by: World.certificate("CERT2").identity))
        try refuses("without its data", launch: w.launch(dataReady: false))
        try refuses("not on the phone") { w.copies = [] }
        try refuses("another certificate on the phone") { w.copies = [w.copy(by: World.certificate("CERT2"))] }
        try refuses("an expired profile on the phone") { w.copies = [w.copy(until: 0)] }
        try refuses("two of them") { w.copies = [w.copy(), w.copy()] }
        try refuses("read before the restart", launch: .init(boot: "BOOT-3", identity: w.target, dataReady: true, certificate: w.certificate.identity))
        try expectThrows(BootstrapError.evidenceDoesNotMatch, "it is installed") { try w.journal.confirmNotInstalled(device: w.device, at: w.time) }
        let badHandoff = PairingHandoffEvidence(protocolType: .rppairing, rawDigest: "bad", canonicalFingerprint: "bad", deviceUDID: udid, minimuxerConnected: true)
        try expectThrows(BootstrapError.evidenceDoesNotMatch, "failed pairing handoff refused") {
            try w.journal.confirmInstalled(launch: w.launch(), device: w.device, pairingHandoff: badHandoff, at: w.time)
        }
        try check(w.journal.attempt?.installBoot == "BOOT-1" && w.journal.attempt?.installDispatched == true && w.journal.next == .recover(.pairingMismatch), "pairing failure keeps original installBoot intact")
        try expectThrows(BootstrapError.wrongPhase, "abandon STILL refused after pairing failure post-install") { try w.journal.abandon() }
        try w.open()
        try check(w.journal.attempt?.installBoot == "BOOT-1" && w.journal.attempt?.installDispatched == true, "reopened journal preserves dispatch state")
        w.pairing = try plistData(makeRPPairingDict(identifier: "RP-B"))
        _ = try w.journal.updatePairingAfterCorrection(data: w.pairing, verifier: MockPairingVerifier(actualUDID: udid, authenticated: true, connected: true))
        try w.confirm()
        try check(w.journal.attempt?.phase == .installed && w.installs == 1 && w.stagedFiles.isEmpty, "corrected pairing settles installed state with ZERO reinstall")

        // The user agrees to exactly what will happen.
        w = try world()
        let asks = try w.journal.preview(release: w.release, mapping: defaultMapping(), certificate: w.certificate, portal: w.portal, capability: w.capability, at: w.time).confirmations
        try check(asks == [.registers(widgetID), .experimentalPairing], "asks for the App ID and the way of pairing")
        for wrong in [[], [.registers(widgetID)], [.experimentalPairing], asks.union([.registers("com.other")])] as [Set<BootstrapConfirmation>] {
            try expectThrows(BootstrapError.notConfirmed, "not agreed to all of it") { try w.begin(wrong) }
        }
        try check(w.journal.attempt == nil && w.ledger.accepted == nil, "nothing began")
        w.osBuild = nil
        try expectThrows(BootstrapError.osMismatch, "the check and the installation are about one iOS build") { try w.begin([]) }
        try w.open()
        try expectThrows(BootstrapError.notConfirmed, "a computer has to be chosen, also for an unknown build") { try w.begin([.registers(widgetID)]) }
        try check(w.begin([.registers(widgetID), .usesComputer]).selectedMethod == .computerAssistedFallback, "setup with a computer")
        w.osBuild = build
        try w.open()
        try expectThrows(BootstrapError.osMismatch, "iOS changed before the pairing") { try w.pair() }
        try w.journal.abandon()
        try w.begin()
        try w.pair()
        w.os = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 1)
        try w.open()
        try expectThrows(BootstrapError.osMismatch, "nor is another pairing taken") { try w.pair() }
        try expectThrows(BootstrapError.osMismatch, "iOS changed before an App ID was asked for") { try w.register() }
        try check(w.asked.isEmpty, "none was asked for")

        // Refused by the certificate, the profiles or the real signatures.
        w = try world()
        w.serials = []
        try expectThrows(BootstrapError.certificateRefused(.init(reasons: [.notListed])), "a certificate that was revoked") { try w.begin() }
        w.serials = ["CERT1"]
        var noRights = defaultMapping()
        noRights.entitlements[.share] = []
        try expectThrows(BootstrapError.compatibilityRefused, "nobody said what a part may do") { try w.begin(mapping: noRights) }
        try w.begin()
        try w.pair()
        w.serials = []
        try expectThrows(BootstrapError.certificateRefused(.init(reasons: [.notListed])), "revoked before an App ID was asked for") { try w.register() }
        w.serials = ["CERT1"]
        try w.register()
        w.profileUntil = 0
        try check((try? w.stage()) == nil && w.uploaded == nil, "expired profiles are not used")
        w.profileUntil = 7 * day
        w.signedBy = World.certificate("CERT2").identity
        try check((try? w.stage()) == nil && w.uploaded == nil, "really signed by another certificate")
        w.signedBy = nil
        w.signedGroups = []
        try check((try? w.stage()) == nil && w.uploaded == nil, "really signed without its groups")
        w.signedGroups = ["group.com.SideStore.SideStore"]
        w.spoils = { try? UpdateFile.write(Data("other".utf8), to: $0) }
        try expectThrows(BootstrapError.packageInvalid, "replaced while it was read") { try w.stage() }
        w.spoils = { _ in }
        try w.open()
        try check(w.journal.next == .stage && w.stagedFiles.count == 2, "after a restart it is staged again")
        try w.stage()
        w.signedBy = World.certificate("CERT2").identity
        try check((try? w.install()) == nil && w.installs == 0, "read again before installing")
        w.signedBy = nil

        // A noted problem stops everything until it is gone.
        try w.journal.recordRecovery(.certificateExpired)
        try expectThrows(BootstrapError.wrongPhase, "not with an open problem") { try w.install() }
        w.serials = []
        try expectThrows(BootstrapError.certificateRefused(.init(reasons: [.notListed])), "the problem is still there") { try w.journal.continueAfterRecovery(w.evidence, at: w.time) }
        w.serials = ["CERT1"]
        try w.journal.continueAfterRecovery(w.evidence, at: w.time)
        try w.install()

        // The installer said yes and did nothing.
        try w.open()
        try check(w.journal.next == .restartAndVerify, "still open after a restart of the installer")
        w.time += 60
        w.boot = "BOOT-2"
        w.isComplete = false
        try expectThrows(BootstrapError.evidenceDoesNotMatch, "half a list does not show that it is missing") { try w.journal.confirmNotInstalled(device: w.device, at: w.time) }
        w.isComplete = true
        try w.journal.confirmNotInstalled(device: w.device, at: w.time)
        try check(w.journal.attempt?.phase == .notInstalled && w.journal.next == .none, "nothing was installed")
        try w.begin()
        try w.ready()
        try w.install()
        try check(w.installs == 2 && w.asked.count == 1, "tried again after a restart, without another App ID")
        // It is there and does not open.
        w.boot = "BOOT-3"
        w.time += 60
        w.copies = [w.copy(by: World.certificate("CERT2"))]
        try expectThrows(BootstrapError.evidenceDoesNotMatch, "something else is there") { try w.journal.confirmNeedsRepair(device: w.device, at: w.time) }
        w.copies = [w.copy()]
        w.time += 60
        try w.journal.confirmNeedsRepair(device: w.device, at: w.time)
        try w.begin()
        try w.pair()
        try expectThrows(BootstrapError.alreadyInstalled, "never installed over a copy as if it was new") { try w.stage() }
        try w.journal.abandon()
        try w.repair()

        // Another copy of Continuum has to be known.
        w = try world()
        let elsewhere = CopyIdentity(sequence: 9, version: "1.0", build: "1", team: "OTHERTEAM1", bundles: [.init(role: .host, identifier: "com.else.continuum", appGroups: ["g"], usesHostProfile: false)])
        w.copies = [w.copy(elsewhere)]
        try w.begin()
        try w.pair()
        try expectThrows(BootstrapError.alreadyInstalled, "a copy nobody mentioned") { try w.register() }
        try w.journal.abandon()
        var known = defaultMapping()
        known = .init(team: known.team, hostIdentifier: known.hostIdentifier, appGroups: known.appGroups, otherCopyIdentifiers: ["com.else.continuum"], entitlements: known.entitlements)
        try w.begin(mapping: known)
        try w.ready()

        // A request that was never sent, and one without an answer.
        w = try world()
        try w.begin()
        try w.pair()
        w.asks = { throw AccountLedger.NotSent() }
        try expectThrows(BootstrapError.notSent, "never sent") { try w.register() }
        try check(w.journal.next == .register(widgetID), "may be sent again")
        try expectThrows(BootstrapError.portalUnusable, "after a new look at the account") { try w.register() }
        w.time += 30
        w.asks = { throw Dropped() }
        try expectThrows(BootstrapError.ambiguousResult, "no answer") { try w.register() }
        try check(w.journal.next == .checkRegistration(widgetID) && w.asked.count == 2, "is looked for, not sent again")
        try w.journal.abandon()
        try check(w.ledger.isOpen(widgetID, team), "giving up does not forget it")

        // Scenario B: a request sent by an update without an answer blocks a first installation.
        w = try world()
        let update = UUID()
        try w.ledger.begin(.update, update, w.release.accepted, team: team, identifiers: [widgetID])
        do { _ = try w.ledger.register(widgetID, for: .update, update, team: team, wanted: [widgetID], at: w.time, w.portal) { _ in throw Dropped() } } catch is Dropped {}
        w.time += 30
        try expectThrows(BootstrapError.compatibilityRefused, "shared AccountLedger cross-flow .unknown request blocks bootstrap begin") { try w.begin() }

        // Scenario C: a newer release accepted by an update.
        w = try world()
        try w.begin()
        let newer = AcceptedRelease(sequence: w.release.manifest.sequence + 1, digest: String(repeating: "f", count: 64), publisher: w.release.publisher)
        try w.ledger.begin(.update, UUID(), newer, team: team, identifiers: [])
        try expectThrows(BootstrapError.staleRelease, "newer release accepted by .update blocks older bootstrap pairing step") { try w.pair() }

        // Scenario D: an earlier update plan holds the last free place.
        w = try world()
        try w.ledger.begin(.update, UUID(), w.release.accepted, team: team, identifiers: ["com.other.reserved"])
        try expectThrows(BootstrapError.compatibilityRefused, "a place planned by an update is not offered") { try w.begin() }
        w.remaining = 2
        try w.begin()
        try w.pair()
        w.remaining = 1
        try expectThrows(BootstrapError.notEnoughAppIDs, "earlier .update plan reserves the last remaining App ID slot") { try w.register() }
        try w.ledger.keepPlan(of: .update, only: nil)
        try w.register()
        try check(w.asked == [widgetID] && w.journal.next == .stage, "bootstrap registers widget once .update plan releases slot")
    }

    // MARK: - 4. Repair Tests

    private static func testRepair(workDir: URL, ipaURL: URL) throws {
        // A copy whose profile ended yesterday. Its App IDs are gone from the free account as well.
        func broken(_ change: (World) -> Void = { _ in }) throws -> World {
            let w = try World(workDir, ipaURL)
            w.copies = [w.copy(until: -day)]
            w.ids = []
            w.remaining = 5
            change(w)
            return w
        }
        func backup(_ w: World, owner: CopyIdentity? = nil) throws -> URL {
            let data = w.folder.appendingPathComponent("Documents-\(UUID().uuidString)"), url = w.folder.appendingPathComponent("backup-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            try Data("saved".utf8).write(to: data.appendingPathComponent("a.txt"))
            _ = try UpdateBackup.create([.init(name: "Documents", url: data)], in: url, owner: owner ?? w.target, now: now, available: 1 << 40, isClosed: { true })
            return url
        }
        let names = Set(allIDs.map(BootstrapConfirmation.registers))

        // The same release, certificate, team and names. Everything else would lose the data.
        var w = try broken()
        try check(w.previewRepair() == names.union([.experimentalPairing, .hasNoBackup, .mayLoseSignIns]), "asks for the same App IDs, and says what can be lost")
        try check(w.previewRepair(backup: backup(w)) == names.union([.experimentalPairing, .mayLoseSignIns]), "with a backup of this copy")
        try expectThrows(BootstrapError.notConfirmed, "not without asking") { try w.repair([]) }
        try w.repair()
        try check(w.journal.attempt?.target == w.target && w.journal.attempt?.target.bundles == w.copies[0].identity.bundles, "keeps every name and group")
        try w.ready()
        try check(Set(w.asked) == Set(allIDs) && w.asked.count == 5, "each name once")
        try w.install()
        w.boot = "BOOT-2"
        w.time += 60
        try expectThrows(BootstrapError.evidenceDoesNotMatch, "the old copy, which has the same name and certificate") { try w.confirm() }
        try w.open()
        try w.journal.confirmNotInstalled(device: w.device, at: w.time)
        try w.repair()
        try w.ready()
        try check(w.asked.count == 5, "no other App IDs when it is tried again")
        try w.install()
        w.boot = "BOOT-3"
        w.time += 60
        w.copies = [w.copy()]
        try expectThrows(BootstrapError.evidenceDoesNotMatch, "it did install") { try w.journal.confirmNotInstalled(device: w.device, at: w.time) }
        try w.confirm()
        try check(w.journal.attempt?.phase == .installed && w.installs == 2, "opens again with its data")

        // It does not open for another reason, before its profile ends.
        w = try broken { $0.copies = [$0.copy(until: 3 * day)]; $0.ids = Set(allIDs) }
        try w.repair()
        try w.ready()
        try w.install()
        w.boot = "BOOT-2"
        w.time += 60
        try expectThrows(BootstrapError.evidenceDoesNotMatch, "the old copy opens after all, but nothing was installed") { try w.confirm() }
        w.copies = [w.copy()]
        try w.confirm()

        // Its private key was only on the phone, inside the app that does not open.
        w = try broken { $0.certificate = World.certificate("CERT2"); $0.copies = [$0.copy(by: World.certificate("CERT1"), until: -day)]; $0.ids = Set(allIDs) }
        try check(w.previewRepair() == [.experimentalPairing, .hasNoBackup, .mayLoseSignIns, .certificate(.replaces(old: "CERT1", new: "CERT2")),
                                        .certificate(.signsAppsAgain), .certificate(.beforeExpiry)], "another certificate of the same team, only when agreed")
        try w.repair()
        try w.ready()
        try check(w.asked.isEmpty, "usable App IDs are kept")
        try w.install()
        w.boot = "BOOT-2"
        w.time += 60
        try expectThrows(BootstrapError.evidenceDoesNotMatch, "still signed by the old one") { try w.confirm() }
        w.copies = [w.copy()]
        try w.confirm()

        // It stops when it cannot be sure what is installed.
        func refuses(_ error: BootstrapError, _ name: String, backup: URL? = nil, _ change: (World) -> Void) throws {
            let w = try broken(change)
            try expectThrows(error, name) { _ = try w.previewRepair(backup: backup) }
            try check(w.journal.attempt == nil && w.asked.isEmpty && w.installs == 0 && w.ledger.accepted == nil, "nothing began: " + name)
        }
        try refuses(.installationUnknown, "installed, but not readable") { $0.apps.formUnion(allIDs); $0.copies = [] }
        try refuses(.installationUnknown, "two with one name") { $0.copies += $0.copies }
        try refuses(.deviceUnusable, "half a list of apps") { $0.isComplete = false }
        func identity(_ w: World, team: String = team, sequence: Int = 10, drop: UpdateRole? = nil) -> CopyIdentity {
            .init(sequence: sequence, version: w.target.version, build: w.target.build, team: team, bundles: w.target.bundles.filter { $0.role != drop })
        }
        for (name, change) in [
            ("another team", { $0.copies = [$0.copy(identity($0, team: "OTHERTEAM1"), until: -day)] }),
            ("a newer copy than the release", { $0.copies = [$0.copy(identity($0, sequence: 11), until: -day)] }),
            ("a release with other parts", { $0.copies = [$0.copy(identity($0, drop: .share), until: -day)] }),
            ("no private key", { $0.certificate = World.certificate("CERT1", key: nil) }),
            ("a certificate that was revoked", { $0.serials = [] }),
            ("a certificate that ended", { $0.certificate = World.certificate("CERT1", until: 0) }),
        ] as [(String, (World) -> Void)] {
            let w = try broken(change)
            do {
                _ = try w.previewRepair()
                throw TestFailure(message: "FAIL: \(name)")
            } catch BootstrapError.certificateRefused(_) { print("PASS: refused: \(name)") }
        }
        w = try broken()
        try expectThrows(BootstrapError.certificateRefused(.init(reasons: [.update(.notEnoughAppIDs(needed: 5, remaining: 4))])), "too few App IDs left") {
            w.remaining = 4
            try w.repair()
        }
        w.remaining = 5
        let stranger = try backup(w, owner: identity(w, team: "OTHERTEAM1"))
        try expectThrows(BootstrapError.backupUnusable, "a backup of another copy") { _ = try w.previewRepair(backup: stranger) }
        try expectThrows(BootstrapError.backupUnusable, "no backup where one was named") { _ = try w.previewRepair(backup: w.folder.appendingPathComponent("none")) }

        // What is installed changed after the user agreed.
        try w.repair()
        try w.pair()
        w.copies = [w.copy()]
        try expectThrows(BootstrapError.installationUnknown, "renewed in the meantime") { try w.register() }
        w.copies = []
        try expectThrows(BootstrapError.installationUnknown, "removed in the meantime") { try w.register() }
        w.copies = [w.copy(until: -day)]
        w.pairing = try plistData(makeRPPairingDict(identifier: "RP-B"))
        try expectThrows(BootstrapError.deviceUnusable, "read through another pairing") { try w.register() }
        try w.pair()
        try w.register()
        try check(w.asked.count == 5, "goes on with the pairing that was verified")

        // The other copy keeps its certificate, and the user is told.
        w = try broken { w in
            let other = CopyIdentity(sequence: 10, version: "1.0.0", build: "100", team: team, bundles: [.init(role: .host, identifier: "com.example.second", appGroups: ["g"], usesHostProfile: false)])
            w.certificate = World.certificate("CERT2")
            w.copies = [w.copy(by: World.certificate("CERT1"), until: -day), w.copy(other, by: World.certificate("CERT1"))]
        }
        try check(w.previewRepair().contains(.certificate(.leaves("com.example.second"))), "names the other copy")
    }
}
