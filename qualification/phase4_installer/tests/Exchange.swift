import CryptoKit
import Foundation

// Reads what Continuum Setup wrote, and writes what it has to read.
@main struct Exchange {
    // As the app would, with what the test says that it finds in itself.
    static func answer(_ folder: URL) throws {
        struct Seen: Decodable {
            let marker: FirstLaunch.Marker, identifier: String, sequence: Int, release: String, os: String, build: String, boot: String
            let parts: [String: FirstLaunch.Part]
        }
        let read = { try Data(contentsOf: folder.appendingPathComponent($0)) }
        let s = try JSONDecoder().decode(Seen.self, from: read("seen.json"))
        let observed = FirstLaunch.Observed(identifier: s.identifier, sequence: s.sequence, release: s.release, os: s.os, build: s.build, boot: s.boot,
                                            parts: Dictionary(uniqueKeysWithValues: s.parts.map { (UpdateRole(rawValue: $0.key)!, $0.value) }))
        try FirstLaunch.answer(read("challenge.json"), marker: s.marker, observed: observed, now: Date()).write(to: folder.appendingPathComponent("answer.json"))
    }

    static func main() throws {
        if CommandLine.arguments[1] == "answer" { return try answer(URL(fileURLWithPath: CommandLine.arguments[2])) }
        let folder = URL(fileURLWithPath: CommandLine.arguments[2]), now = Date(), team = "TEAM123456"
        let ledger = try AccountLedger(folder: folder)
        func portal(_ names: [String], _ time: Date) -> PortalSnapshot {
            .init(team: team, takenAt: time, isComplete: true, identifiers: names, remaining: 9)
        }
        if CommandLine.arguments[1] == "write" {
            let root = Curve25519.Signing.PrivateKey(), key = Curve25519.Signing.PrivateKey(), encoder = JSONEncoder()
            func sign(_ name: String, _ key: Curve25519.Signing.PrivateKey, _ payload: Data, _ context: Data) throws -> Data {
                try encoder.encode(SignedFile(keyID: name, payload: payload, signature: key.signature(for: context + payload)))
            }
            func date(_ days: Double) -> Double { now.addingTimeInterval(days * 86400).timeIntervalSinceReferenceDate }
            let list = try JSONSerialization.data(withJSONObject: ["schema": 1, "epoch": 3, "expiresAt": date(9), "releaseFloor": 2, "keys": [[
                "id": "k", "publicKey": key.publicKey.rawRepresentation.base64EncodedString(), "channels": ["beta"], "validFrom": date(-1), "validUntil": date(9),
            ] as [String: Any]]] as [String: Any])
            let keysFile = try sign("root", root, list, UpdateRoot.context)
            let bundles: [UpdateManifest.Bundle] = [.init(role: .host, path: "", identifier: "com.example.continuum"),
                                                    .init(role: .liveProcess, path: "PlugIns/LiveProcess.appex", identifier: "com.example.continuum.LiveProcess")]
            let manifest = UpdateManifest(schema: 1, channel: "beta", sequence: 7, version: "1.2", build: "9", variant: .primary, minimumOS: "17.0",
                                          expiresAt: now.addingTimeInterval(86400), sources: ["continuum": String(repeating: "a", count: 40)],
                                          artifact: .init(size: 3, sha256: String(repeating: "b", count: 64)), bundles: bundles)
            let releaseFile = try sign("k", key, encoder.encode(manifest), UpdateTrust.context)
            let keys = try UpdateRoot(keys: ["root": root.publicKey.rawRepresentation]).verify(keysFile, accepted: nil, now: now)
            let release = try UpdateTrust(publishers: keys, channel: "beta").verify(releaseFile, accepted: nil, os: .init(majorVersion: 27, minorVersion: 2, patchVersion: 0), now: now)
            for (name, data) in [("root", root.publicKey.rawRepresentation), ("keys.json", keysFile), ("release.json", releaseFile), ("digest", Data(release.digest.utf8))] {
                try data.write(to: folder.appendingPathComponent(name))
            }
            try ledger.adopt(keys)
            try ledger.begin(.update, UUID(), release.accepted, team: team, identifiers: ["com.a", "com.planned"])
            func ask(_ name: String, _ after: Double) throws {
                guard try !ledger.request(name, team: team, at: now.addingTimeInterval(after), portal([], now.addingTimeInterval(after))) else { fatalError("there already") }
            }
            try ask("com.a", 0)
            try ask("com.b", 1)
            try ledger.notSent("com.b", team: team)
            try ask("com.c", 2)
            try ledger.answered("com.c", team: team, at: now.addingTimeInterval(2))
            guard try ledger.checkRequests(portal(["com.c"], now.addingTimeInterval(3)), at: now.addingTimeInterval(3)).isEmpty else { fatalError("found") }
        } else {
            let open = ledger.openRequests.filter { $0.team == team }.map(\.identifier)
            guard open.count == 1, let accepted = ledger.accepted, ledger.keys != nil else { fatalError("not read: \(open)") }
            // The app may not send it again either, and finds it once it is there.
            do { _ = try ledger.request(open[0].uppercased(), team: team, at: now, portal([], now)); fatalError("asked again") } catch UpdateJournalError.wrongStep {}
            guard ledger.reservations(besides: .update).count == Int(CommandLine.arguments[3]) else { fatalError("places: \(ledger.reservations(besides: .update))") }
            guard try ledger.checkRequests(portal(open, now), at: now) == open else { fatalError("not found") }
            print(accepted.digest)
        }
    }
}
