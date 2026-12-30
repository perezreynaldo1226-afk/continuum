import CryptoKit
import Foundation

extension UpdateContractTests {
    static func handoffs() throws {
        let team = "TEAM123456", phone = "PHONE/com.example.continuum", signer = Data("signing key".utf8)
        let manager = FileManager.default

        // One phone with Continuum on it, and a computer or a-Shell that repairs it.
        struct World {
            let shared: URL, app: URL, setup: URL
            var ledger: URL { app.appendingPathComponent("account.json") }
            var page: URL { shared.appendingPathComponent("handoff.json") }
            func side(_ side: AccountHandoff.Side, _ installation: String, _ key: Data, own: URL? = nil) -> AccountHandoff {
                AccountHandoff(side: side, installation: installation, signingKey: key, shared: shared, own: own ?? (side == .app ? app : setup))
            }
        }
        func world() throws -> World { World(shared: try folder(), app: try folder(), setup: try folder()) }
        func portal(_ names: [String], _ time: Date) -> PortalSnapshot { .init(team: team, takenAt: time, isComplete: true, identifiers: names, remaining: 9) }
        // As Continuum asks for an App ID: written down while it owns the record.
        func ask(_ w: World, _ name: String) throws {
            try w.side(.app, phone, signer).act(ledger: w.ledger) {
                _ = try AccountLedger(folder: w.app).request(name, team: team, at: now, portal([], now))
            }
        }
        func open(_ record: Data) throws -> [String] {
            let place = try folder()
            try record.write(to: place.appendingPathComponent("account.json"))
            return try AccountLedger(folder: place).openRequests.map(\.identifier)
        }
        func park(_ w: World, quiet: Bool = true) throws { try w.side(.app, phone, signer).park(ledger: w.ledger, isQuiet: quiet) }
        func refused(_ error: HandoffError, _ what: String, _ body: () throws -> Void) throws {
            do { try body() } catch let found as HandoffError { return try require(found == error, "\(what): \(found)") }
            throw Failure.assertion(what + ": allowed")
        }
        func empty(_ change: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
            var record: [String: Any] = ["schema": 1, "requests": [], "found": [], "plans": []]
            change(&record)
            return try JSONSerialization.data(withJSONObject: record)
        }

        // From one to the other and back, with an open request on each side.
        var w = try world()
        let repair = UUID()
        try ask(w, "com.a")
        var app = w.side(.app, phone, signer), setup = w.side(.setup, phone, signer)
        try refused(.notOwner, "it was never put down") { _ = try setup.take(repair) }
        try refused(.notQuiet, "something still runs") { try park(w, quiet: false) }
        try park(w)
        let taken = try setup.take(repair)
        try require(open(taken) == ["com.a"], "the open request goes along")
        try refused(.notOwner, "Continuum has to wait") { try ask(w, "com.b") }
        try refused(.notOwner, "nor can it put down what it does not have") { try park(w) }
        try require(open(Data(contentsOf: w.ledger)) == ["com.a"], "nothing was written down")
        let place = try folder()
        try taken.write(to: place.appendingPathComponent("account.json"))
        _ = try AccountLedger(folder: place).request("com.c", team: team, at: now + 1, portal([], now + 1))
        let more = try Data(contentsOf: place.appendingPathComponent("account.json"))
        try setup.save(more, repair)
        try refused(.lostRequests, "a request got lost") { try setup.save(empty(), repair) }
        try refused(.unreadable, "not a record") { try setup.save(Data("{}".utf8), repair) }
        try refused(.notQuiet, "an installation is not settled") { try setup.giveBack(repair, isQuiet: false) }
        try setup.giveBack(repair, isQuiet: true)
        try setup.giveBack(repair, isQuiet: true)
        try refused(.notOwner, "given back is given back") { try setup.save(more, repair) }
        try refused(.notOwner, "nobody takes it before Continuum has read it") { _ = try setup.take(UUID()) }
        try app.act(ledger: w.ledger) { try require(open(Data(contentsOf: w.ledger)) == ["com.a", "com.c"], "Continuum knows both requests before it acts") }
        do { try ask(w, "com.c"); throw Failure.assertion("asked twice") } catch UpdateJournalError.wrongStep {}
        print("PASS: the record goes to Setup and back, with every open request")

        // Two repairs at once, and one that lost its answer.
        w = try world()
        try continuum(w).act(ledger: w.ledger) {}
        try park(w)
        let first = w.side(.setup, phone, signer), second = w.side(.setup, phone, signer, own: try folder())
        _ = try first.take(repair)
        try refused(.notOwner, "another repair") { _ = try second.take(UUID()) }
        try refused(.notOwner, "another repair saves") { try second.save(empty(), UUID()) }
        try refused(.notOwner, "another repair gives back") { try second.giveBack(UUID(), isQuiet: true) }
        _ = try first.take(repair)
        try first.save(empty(), repair)
        print("PASS: only one repair at a time, which can go on after a lost answer")

        // Continuum was suspended in the middle, and wakes up while Setup has the record.
        w = try world()
        app = w.side(.app, phone, signer)
        try app.act(ledger: w.ledger) {}
        try refused(.notOwner, "it did not put it down before it stopped") { _ = try w.side(.setup, phone, signer).take(repair) }
        try app.act(ledger: w.ledger) {
            try refused(.busy, "in the middle of a step") { _ = try w.side(.setup, phone, signer).take(repair) }
            try refused(.busy, "nor can it be put down there") { try park(w) }
        }
        try park(w)
        _ = try w.side(.setup, phone, signer).take(repair)
        var ran = false
        try refused(.notOwner, "it wakes up too late") { try app.act(ledger: w.ledger) { ran = true } }
        try require(!ran, "nothing ran")
        print("PASS: a suspended copy can't act once Setup has the record")

        // A page that is missing, damaged, old, or about something else.
        w = try world()
        app = w.side(.app, phone, signer)
        setup = w.side(.setup, phone, signer)
        try refused(.unreadable, "there is none") { _ = try setup.take(repair) }
        try app.act(ledger: w.ledger) {}
        try manager.removeItem(at: w.page)
        try app.act(ledger: w.ledger) {}            // Only Continuum had it, so it can make a new one.
        try require(manager.fileExists(atPath: w.page.path), "a new page")
        try park(w)
        let parked = try Data(contentsOf: w.page)
        var changed = parked
        changed[parked.count / 2] = parked[parked.count / 2] == 0x41 ? 0x42 : 0x41      // A or B
        for (what, data) in [("half", parked.prefix(parked.count / 2)), ("empty", Data()), ("changed", changed)] {
            try Data(data).write(to: w.page)
            try refused(.unreadable, what) { _ = try setup.take(repair) }
            try refused(.unreadable, what + ", and Setup may have had it") { try app.act(ledger: w.ledger) {} }
        }
        try manager.removeItem(at: w.page)
        try refused(.unreadable, "gone while it was put down") { try app.act(ledger: w.ledger) {} }
        try parked.write(to: w.page)
        try refused(.unreadable, "another key") { _ = try w.side(.setup, phone, Data("other".utf8), own: folder()).take(repair) }
        try refused(.unreadable, "another phone") { _ = try w.side(.setup, "OTHER/com.example.continuum", signer, own: folder()).take(repair) }
        _ = try setup.take(repair)
        let mine = try Data(contentsOf: w.page)
        try parked.write(to: w.page)
        try refused(.stale, "an older page for Setup") { _ = try setup.take(repair) }
        try mine.write(to: w.page)
        try setup.giveBack(repair, isQuiet: true)
        try app.act(ledger: w.ledger) {}
        try mine.write(to: w.page)
        try refused(.stale, "an older page for Continuum") { try app.act(ledger: w.ledger) {} }
        try refused(.stale, "an older page for the repair") { try setup.save(empty(), repair) }
        print("PASS: a missing, damaged, foreign or older page gives nobody the record")

        // Two histories that got to the same number.
        w = try world()
        try continuum(w).act(ledger: w.ledger) {}
        try park(w)
        let same = try Data(contentsOf: w.page)
        _ = try w.side(.setup, phone, signer).take(repair)
        let one = try Data(contentsOf: w.page)
        try same.write(to: w.page)
        _ = try w.side(.setup, phone, signer, own: folder()).take(UUID())
        try refused(.stale, "the same number with another content") { _ = try w.side(.setup, phone, signer).take(repair) }
        try one.write(to: w.page)
        _ = try w.side(.setup, phone, signer).take(repair)

        // Stopped after each file that is written: every step can be done again.
        for lost in ["seen", "ledger", "page"] {
            w = try world()
            try ask(w, "com.a")
            try park(w)
            setup = w.side(.setup, phone, signer)
            _ = try setup.take(repair)
            try setup.giveBack(repair, isQuiet: true)
            let before = (page: try Data(contentsOf: w.page), seen: try Data(contentsOf: w.app.appendingPathComponent("handoff-seen.json")), ledger: try Data(contentsOf: w.ledger))
            try continuum(w).act(ledger: w.ledger) {}
            switch lost {
            case "seen": try before.seen.write(to: w.app.appendingPathComponent("handoff-seen.json"))
            case "ledger":                          // Taken over, but the page does not say so yet.
                try before.page.write(to: w.page)
                try before.seen.write(to: w.app.appendingPathComponent("handoff-seen.json"))
            default:                                // Not even that.
                try before.page.write(to: w.page)
                try before.seen.write(to: w.app.appendingPathComponent("handoff-seen.json"))
                try before.ledger.write(to: w.ledger)
            }
            try continuum(w).act(ledger: w.ledger) { try require(open(Data(contentsOf: w.ledger)) == ["com.a"], lost) }
            try park(w)
            _ = try setup.take(UUID())
        }
        // The disk is full: nobody acts on what was not written down.
        w = try world()
        app = w.side(.app, phone, signer)
        try app.act(ledger: w.ledger) {}
        try park(w)
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: w.app.path)
        if geteuid() != 0 {
            ran = false
            try refused(.unreadable, "what it saw could not be written down") { try app.act(ledger: w.ledger) { ran = true } }
            try require(!ran, "nothing ran without a page")
        }
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: w.app.path)
        try app.act(ledger: w.ledger) {}
        print("PASS: every step can be done again after a stop")

        // What may not get lost on the way.
        func keys(_ epoch: Int, _ publishers: [String]) -> [String: Any] { ["epoch": epoch, "digest": "d", "publishers": publishers, "releaseFloor": 0, "file": ""] }
        func release(_ sequence: Int, _ digest: String = "d") -> [String: Any] { ["sequence": sequence, "digest": digest, "publisher": "p"] }
        func moves(_ old: (inout [String: Any]) -> Void, _ new: (inout [String: Any]) -> Void) throws -> Bool {
            let w = try world(), id = UUID()
            try empty(old).write(to: w.ledger)
            try continuum(w).act(ledger: w.ledger) {}
            try park(w)
            let setup = w.side(.setup, phone, signer)
            _ = try setup.take(id)
            do { try setup.save(empty(new), id); return true } catch HandoffError.lostRequests { return false }
        }
        let full: (inout [String: Any]) -> Void = { $0["keys"] = keys(2, ["p"]); $0["accepted"] = release(5) }
        try require(moves(full, full), "the same")
        try require(moves(full) { $0["keys"] = keys(3, ["p"]); $0["accepted"] = release(6) }, "newer")
        try require(!moves(full) { $0["keys"] = keys(1, ["p"]); $0["accepted"] = release(5) }, "an older key list")
        try require(!moves(full) { $0["accepted"] = release(5) }, "no key list")
        try require(!moves(full) { $0["keys"] = keys(2, ["p"]); $0["accepted"] = release(4) }, "an older release")
        try require(!moves(full) { $0["keys"] = keys(2, ["p"]); $0["accepted"] = release(5, "e") }, "another release with the same number")
        try require(!moves(full) { $0["keys"] = keys(2, ["p"]) }, "no release")
        try require(moves(full) { $0["keys"] = keys(3, ["q"]) }, "a revoked publisher")
        func request(_ state: String) -> [String: Any] { ["team": team, "identifier": "com.a", "askedAt": 0, "state": state, "checks": 0] }
        try require(!moves({ $0["requests"] = [request("unknown")] }) { $0["requests"] = [request("notSent")] }, "Setup can't know that it was not sent")
        try require(moves({ $0["requests"] = [request("unknown")] }) { $0["found"] = [["team": team, "identifier": "COM.A", "seenAt": 0]] }, "found")
        let plan: [String: Any] = ["flow": "update", "attempt": UUID().uuidString, "release": release(5), "team": team, "identifiers": ["com.a"]]
        try require(!moves({ $0["plans"] = [plan] }) { _ in }, "an update keeps its places")
        print("PASS: requests, places, key list and newest release can't get lost")

        // Setup may take back a request of its own that it can prove was not sent.
        w = try world()
        try continuum(w).act(ledger: w.ledger) {}
        try park(w)
        setup = w.side(.setup, phone, signer)
        _ = try setup.take(repair)
        try setup.save(empty { $0["requests"] = [request("unknown")] }, repair)
        try setup.save(empty { $0["requests"] = [request("notSent")] }, repair)

        func continuum(_ w: World) -> AccountHandoff { w.side(.app, phone, signer) }
    }
}
