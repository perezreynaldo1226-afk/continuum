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
struct AccountLedgerCoordinatorTests {
    static let now = Date(timeIntervalSince1970: 2_000_000_000)
    static let team = "TEAM123456"
    static let widgetID = "com.example.continuum.LiveWidget"
    static let shareID = "com.example.continuum.ShareExtension"

    static func main() throws {
        guard CommandLine.arguments.count >= 2 else {
            throw TestFailure(message: "usage: account-ledger-tests <work-dir>")
        }
        let workDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try testOwnershipAndCrossFlowRequests(workDir: workDir)
        try testTrustAndRollbackFloor(workDir: workDir)
        try testLegacyMigration()
        print("All unified account ledger tests passed.")
    }

    private static func makeKeys(
        owner: Curve25519.Signing.PrivateKey,
        publisher: Curve25519.Signing.PrivateKey,
        epoch: Int,
        untilOffset: TimeInterval = 3600
    ) throws -> PublisherKeys {
        let payload = try JSONSerialization.data(withJSONObject: [
            "schema": 1,
            "epoch": epoch,
            "releaseFloor": 0,
            "expiresAt": now.addingTimeInterval(untilOffset).timeIntervalSinceReferenceDate,
            "keys": [[
                "id": "k\(epoch)",
                "publicKey": publisher.publicKey.rawRepresentation.base64EncodedString(),
                "channels": ["beta"],
                "validFrom": now.addingTimeInterval(-60).timeIntervalSinceReferenceDate,
                "validUntil": now.addingTimeInterval(untilOffset).timeIntervalSinceReferenceDate,
            ]],
        ], options: .sortedKeys)
        let sig = try owner.signature(for: UpdateRoot.context + payload)
        let signed = try JSONSerialization.data(withJSONObject: [
            "keyID": "root",
            "payload": payload.base64EncodedString(),
            "signature": sig.base64EncodedString(),
        ])
        let root = UpdateRoot(keys: ["root": owner.publicKey.rawRepresentation])
        return try root.verify(signed, accepted: nil, now: now)
    }

    private static func testOwnershipAndCrossFlowRequests(workDir: URL) throws {
        let dir = workDir.appendingPathComponent("ledger-\(UUID().uuidString)")
        let updateOwner = ActiveFlowOwner(kind: .update, attemptID: UUID(), team: team, acquiredAt: now)
        let bootstrapOwner = ActiveFlowOwner(kind: .bootstrap, attemptID: UUID(), team: team, acquiredAt: now)
        let certOwner = ActiveFlowOwner(kind: .certificateReplacement, attemptID: UUID(), team: team, acquiredAt: now)

        do {
            let ledger = try AccountLedgerCoordinator(folder: dir)
            try ledger.claimOwner(updateOwner)
            try ledger.claimOwner(updateOwner) // idempotent for same owner

            // Bootstrap and certificate replacement blocked while update owns ledger.
            try expectThrows(.ownerConflict(existing: updateOwner), "bootstrap blocked while update holds ledger") {
                try ledger.claimOwner(bootstrapOwner)
            }
            try expectThrows(.ownerConflict(existing: updateOwner), "certificate replacement blocked while update holds ledger") {
                try ledger.claimOwner(certOwner)
            }

            // Update reserves widgetID on fresh portal (remaining: 1).
            let p0 = PortalSnapshot(team: team, takenAt: now, isComplete: true, identifiers: [], remaining: 1)
            try ledger.reserveAndRecordRequest(owner: updateOwner, identifier: widgetID, targetMissingIDs: [widgetID], portal: p0, at: now)
            try check(ledger.openRequests.count == 1, "update request durably recorded as .unknown")

            // Update releases ownership (e.g., pre-dispatch abandon), but .unknown request MUST survive!
            try ledger.releaseOwner(kind: .update, attemptID: updateOwner.attemptID, team: team)
            try check(ledger.openRequests.count == 1, "abandoning update preserves .unknown App ID request")
        }

        // Reopen from disk in a fresh bootstrap flow — verifies flock released and request persisted!
        let later = now.addingTimeInterval(30)
        let ledger2 = try AccountLedgerCoordinator(folder: dir)
        try ledger2.claimOwner(bootstrapOwner)

        // Same-ID duplicate request refused across flows.
        let pLaterMissing = PortalSnapshot(team: team, takenAt: later, isComplete: true, identifiers: [], remaining: 1)
        try expectThrows(.requestAlreadyOpen(identifier: widgetID.uppercased()), "bootstrap cannot re-request widgetID held open by update") {
            try ledger2.reserveAndRecordRequest(owner: bootstrapOwner, identifier: widgetID.uppercased(), targetMissingIDs: [widgetID], portal: pLaterMissing, at: later)
        }

        // Different ID (shareID) must reserve widgetID too -> remaining 1 < needed 2!
        try expectThrows(.notEnoughAppIDs(needed: 2, remaining: 1), "bootstrap reserves unrelated .unknown ID from update flow") {
            try ledger2.reserveAndRecordRequest(owner: bootstrapOwner, identifier: shareID, targetMissingIDs: [shareID], portal: pLaterMissing, at: later)
        }

        // Equal-timestamp portal cannot settle open request.
        let pEqual = PortalSnapshot(team: team, takenAt: now, isComplete: true, identifiers: [widgetID], remaining: 1)
        try expectThrows(.portalUnusable, "equal-timestamp portal cannot settle cross-flow request") {
            _ = try ledger2.checkRegistrations(portal: pEqual, at: now)
        }

        // Strictly-newer portal confirms widgetID registered and settles request.
        let pSettled = PortalSnapshot(team: team, takenAt: later, isComplete: true, identifiers: [widgetID], remaining: 1)
        let found = try ledger2.checkRegistrations(portal: pSettled, at: later)
        try check(found == [widgetID] && ledger2.openRequests.isEmpty, "strictly-newer portal settles cross-flow request")

        // Now bootstrap can reserve shareID with remaining: 1!
        try ledger2.reserveAndRecordRequest(owner: bootstrapOwner, identifier: shareID, targetMissingIDs: [shareID], portal: pSettled, at: later)
        try check(ledger2.openRequests.count == 1 && ledger2.openRequests[0].identifier == shareID, "shareID reserved after widgetID settled")
    }

    private static func testTrustAndRollbackFloor(workDir: URL) throws {
        let dir = workDir.appendingPathComponent("trust-\(UUID().uuidString)")
        let ledger = try AccountLedgerCoordinator(folder: dir)
        let owner = Curve25519.Signing.PrivateKey()
        let pub1 = Curve25519.Signing.PrivateKey()
        let pub2 = Curve25519.Signing.PrivateKey()

        let keys1 = try makeKeys(owner: owner, publisher: pub1, epoch: 1)
        try ledger.adoptKeys(keys1)
        let fp1 = updateHex(SHA256.hash(data: pub1.publicKey.rawRepresentation))
        try ledger.recordAcceptedRelease(AcceptedRelease(sequence: 10, digest: String(repeating: "a", count: 64), publisher: fp1))

        // Sequence rollback and same-sequence conflict rejected across flows.
        try expectThrows(.staleRelease, "sequence rollback rejected") {
            try ledger.recordAcceptedRelease(AcceptedRelease(sequence: 9, digest: String(repeating: "b", count: 64), publisher: fp1))
        }
        try expectThrows(.conflictingRelease, "same-sequence digest conflict rejected") {
            try ledger.recordAcceptedRelease(AcceptedRelease(sequence: 10, digest: String(repeating: "c", count: 64), publisher: fp1))
        }

        // Revoking pub1 in epoch 2 clears acceptedRelease tied to pub1.
        let keys2 = try makeKeys(owner: owner, publisher: pub2, epoch: 2)
        try ledger.adoptKeys(keys2)
        try check(ledger.state.acceptedRelease == nil, "revoking publisher key clears old acceptedRelease floor")

        // Epoch rollback rejected (epoch 1 after epoch 2).
        try expectThrows(.rollbackKeys, "key epoch rollback rejected") {
            try ledger.adoptKeys(keys1)
        }
    }

    private static func testLegacyMigration() throws {
        let owner = Curve25519.Signing.PrivateKey()
        let pub1 = Curve25519.Signing.PrivateKey()
        let keys1 = try makeKeys(owner: owner, publisher: pub1, epoch: 1)
        let fp1 = updateHex(SHA256.hash(data: pub1.publicKey.rawRepresentation))
        let uOwner = ActiveFlowOwner(kind: .update, attemptID: UUID(), team: team, acquiredAt: now)
        let bOwner = ActiveFlowOwner(kind: .bootstrap, attemptID: UUID(), team: team, acquiredAt: now)

        // Simultaneous active flows fail closed.
        let s1 = AccountLedgerCoordinator.LegacySnapshot(sourceKind: .update, hasActiveFlow: true, activeOwner: uOwner, keys: keys1, acceptedRelease: nil, requests: [])
        let s2 = AccountLedgerCoordinator.LegacySnapshot(sourceKind: .bootstrap, hasActiveFlow: true, activeOwner: bOwner, keys: keys1, acceptedRelease: nil, requests: [])
        try expectThrows(.migrationConflict("simultaneous active flows cannot be merged"), "conflicting active flows refused during migration") {
            _ = try AccountLedgerCoordinator.mergeLegacySnapshots([s1, s2])
        }

        // Conflicting same-sequence acceptedRelease digests fail closed.
        let rA = AcceptedRelease(sequence: 5, digest: String(repeating: "a", count: 64), publisher: fp1)
        let rB = AcceptedRelease(sequence: 5, digest: String(repeating: "b", count: 64), publisher: fp1)
        let c1 = AccountLedgerCoordinator.LegacySnapshot(sourceKind: .update, hasActiveFlow: false, activeOwner: nil, keys: keys1, acceptedRelease: rA, requests: [])
        let c2 = AccountLedgerCoordinator.LegacySnapshot(sourceKind: .bootstrap, hasActiveFlow: false, activeOwner: nil, keys: keys1, acceptedRelease: rB, requests: [])
        try expectThrows(.migrationConflict("conflicting accepted release digests at sequence 5"), "conflicting release digests refused during migration") {
            _ = try AccountLedgerCoordinator.mergeLegacySnapshots([c1, c2])
        }

        // Conservative merge: .unknown wins over .notSent, keeps earliest askedAt and newest checkedAt.
        let earlier = now.addingTimeInterval(-120)
        let checked = now.addingTimeInterval(-10)
        let reqNotSent = UpdateJournal.Request(team: team, identifier: widgetID.uppercased(), askedAt: now, state: .notSent, checks: 0, checkedAt: nil)
        let reqUnknown = UpdateJournal.Request(team: team, identifier: widgetID, askedAt: earlier, state: .unknown, checks: 2, checkedAt: checked)
        let m1 = AccountLedgerCoordinator.LegacySnapshot(sourceKind: .update, hasActiveFlow: true, activeOwner: uOwner, keys: keys1, acceptedRelease: rA, requests: [reqNotSent])
        let m2 = AccountLedgerCoordinator.LegacySnapshot(sourceKind: .bootstrap, hasActiveFlow: false, activeOwner: nil, keys: keys1, acceptedRelease: nil, requests: [reqUnknown])
        let merged = try AccountLedgerCoordinator.mergeLegacySnapshots([m1, m2])
        try check(merged.activeOwner == uOwner && merged.requests.count == 1 && merged.requests[0].state == .unknown && merged.requests[0].askedAt == earlier && merged.requests[0].checkedAt == checked && merged.requests[0].checks == 2, "legacy merge conservatively preserves .unknown, earliest askedAt, and newest checkedAt")
    }
}
