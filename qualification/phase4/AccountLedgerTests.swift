import Foundation

// An update and a first installation that share one account.
extension UpdateContractTests {
    static func ledgers() throws {
        struct Lost: Error {}
        let manager = FileManager.default, widget = mine + ".LiveWidget", share = mine + ".ShareExtension", team = "TEAM123456"
        func adding(_ roles: Set<UpdateRole>) throws -> UpdatePlan {
            let old = bundles().filter { !roles.contains($0.role) }
            return try plan(nil, copy(old), signer(), portal(old.map(\.identifier), remaining: roles.count))
        }
        func journal(_ place: URL, _ ledger: AccountLedger) throws -> UpdateJournal {
            try UpdateJournal(folder: place, ledger: ledger, root: root, channel: "beta", os: ios)
        }
        func begin(_ journal: UpdateJournal, _ value: UpdatePlan) throws {
            try journal.begin(value, release: release(), at: now, confirmed: value.confirmations, backup: backup(of: value.previous))
        }
        let other = UUID(), newest = try release().accepted
        // The first installation, as `BootstrapJournal` would use it.
        func install(_ ledger: AccountLedger, _ names: [String], _ team: String = team) throws { try ledger.begin(.bootstrap, other, newest, team: team, identifiers: names) }
        func ask(_ ledger: AccountLedger, _ name: String, _ wanted: [String]? = nil, _ account: PortalSnapshot, at time: Date = now, sent: (String) throws -> Void = { _ in }) throws -> Bool {
            try ledger.register(name, for: .bootstrap, other, team: account.team, wanted: wanted ?? [name], at: time, account, sent)
        }
        func never(_ name: String) throws { throw Failure.assertion(name + ": asked again") }
        func world() throws -> (URL, AccountLedger) {
            let place = try folder(), ledger = try AccountLedger(folder: place)
            try ledger.adopt(keys)
            return (place, ledger)
        }

        // The same App ID, asked for by either flow, with the answer lost.
        do {
            let (place, ledger) = try world(), update = try journal(place, ledger)
            try begin(update, adding([.widget]))
            try install(ledger, [widget, share])
            do { _ = try ask(ledger, widget, nil, portal([], remaining: 9), sent: { _ in throw Lost() }) } catch is Lost {}
            try require(update.next == .checkRegistration(widget), "the update sees the request of the installation")
            try rejects(UpdateJournalError.wrongStep, "same App ID again") { try update.register(at: now, portal([], remaining: 9)) { _ in try never("update") } }
            // The installation looks, and the update finds it in the account.
            try require(ledger.checkRequests(portal([widget], age: -5), at: now.addingTimeInterval(5)) == [widget], "found by the other flow")
            try require(update.next == .register(widget), "the update still has to look")
            try rejects(UpdateJournalError.portalUnusable, "list from before it was found") { try update.register(at: now.addingTimeInterval(5), portal([], remaining: 9, age: -4)) { _ in try never("old list") } }
            try update.register(at: now.addingTimeInterval(6), portal([widget], remaining: 0, age: -6)) { _ in try never("found") }
            try require(update.next == .stage, "one App ID for both")
        }
        do {
            let (place, ledger) = try world(), update = try journal(place, ledger)
            try begin(update, adding([.widget]))
            do { try update.register(at: now, portal([], remaining: 9)) { _ in throw Lost() } } catch is Lost {}
            try update.abandon()
            try install(ledger, [widget])
            try rejects(UpdateJournalError.wrongStep, "after a cancelled update") { _ = try ask(ledger, widget, nil, portal([], remaining: 9, age: -5), at: now.addingTimeInterval(5), sent: never) }
            try require(ledger.isOpen(widget.uppercased(), team) && !ledger.isOpen(widget, "OTHER"), "open for this team")
        }

        // Too few places: whoever planned first gets them, and nobody waits for ever.
        do {
            let (place, ledger) = try world(), update = try journal(place, ledger)
            try install(ledger, [share])
            try begin(update, adding([.widget]))
            for remaining in [0, 1] {
                try rejects(UpdateJournalError.notEnoughAppIDs, "last place is planned") { try update.register(at: now, portal([], remaining: remaining)) { _ in try never("planned") } }
            }
            func names(_ flow: AccountLedger.Flow) -> [String] { ledger.reservations(besides: flow).map { "\($0.identifier) \($0.state)" } }
            try require(names(.update) == [share + " notSent"] && names(.bootstrap) == [widget + " notSent"], "places kept for the other flow")
            try require(!ask(ledger, share, nil, portal([], remaining: 1)), "the first one gets it")
            try require(names(.update) == [share + " unknown"] && names(.bootstrap) == [share + " unknown", widget + " notSent"], "and for an open request")
            try rejects(UpdateJournalError.notEnoughAppIDs, "last place may be taken") { try update.register(at: now.addingTimeInterval(4), portal([], remaining: 1, age: -4)) { _ in try never("open") } }
            try require(ledger.checkRequests(portal([share], age: -5), at: now.addingTimeInterval(5)) == [share], "settled")
            try require(names(.update).isEmpty, "nothing to keep once it is there")
            // This list was read before the other App ID was there.
            for age in [-4, -5] as [TimeInterval] { try rejects(UpdateJournalError.portalUnusable, "old number of places") { try update.register(at: now.addingTimeInterval(5), portal([], remaining: 9, age: age)) { _ in try never("old") } } }
            var sent: [String] = []
            // The list that settled it is new enough.
            try update.register(at: now.addingTimeInterval(6), portal([share], remaining: 1, age: -5)) { sent.append($0) }
            try require(sent == [widget], "then the second one")
        }
        do {
            let (place, ledger) = try world(), update = try journal(place, ledger)
            try install(ledger, [share])
            try begin(update, adding([.widget]))
            try ledger.keepPlan(of: .bootstrap, only: nil)
            try update.register(at: now, portal([], remaining: 1)) { _ in }
            try require(update.next == .checkRegistration(widget), "a cancelled plan keeps no place")
        }
        do {
            let (place, ledger) = try world(), update = try journal(place, ledger)
            try install(ledger, [share], "OTHER")
            try begin(update, adding([.widget]))
            try update.register(at: now, portal([], remaining: 1)) { _ in }
            try require(!ask(ledger, share, nil, portal([], remaining: 1, team: "OTHER")), "teams do not share places")
        }
        // The same when the first flow is over, but its App ID is not settled or
        // was only just seen.
        do {
            let (place, ledger) = try world(), update = try journal(place, ledger)
            try install(ledger, [share])
            try begin(update, adding([.widget]))
            _ = try ask(ledger, share, nil, portal([], remaining: 2))
            try ledger.keepPlan(of: .bootstrap, only: nil)
            try rejects(UpdateJournalError.notEnoughAppIDs, "still open") { try update.register(at: now.addingTimeInterval(4), portal([], remaining: 1, age: -4)) { _ in try never("open") } }
            _ = try ledger.checkRequests(portal([share], age: -5), at: now.addingTimeInterval(5))
            try rejects(UpdateJournalError.portalUnusable, "seen after this list") { try update.register(at: now.addingTimeInterval(5), portal([], remaining: 9, age: -4)) { _ in try never("seen") } }
        }
        // An update that is cancelled or over keeps no places either.
        for finished in [false, true] {
            let (place, ledger) = try world(), update = try journal(place, ledger), time = now.addingTimeInterval(9)
            try begin(update, adding([.widget]))
            try install(ledger, [share])
            if finished {
                try update.register(at: now, portal([], remaining: 1)) { _ in }
                _ = try update.checkRegistrations(portal([widget], age: -5), at: now.addingTimeInterval(5))
                try update.stage(at: now) { _ in }
                try update.install(boot: "one", at: now, backup: backup(update.attempt?.backup.id)) { _ in true }
                try update.resolve(evidence(12, boot: "one"))
                try require(update.attempt?.phase == .updated, "updated")
            } else {
                try rejects(UpdateJournalError.notEnoughAppIDs, "planned first") { _ = try ask(ledger, share, nil, portal([], remaining: 1), sent: never) }
                try update.abandon()
            }
            try require(!ask(ledger, share, nil, portal([], remaining: 1, age: -9), at: time), "the place is free, finished: \(finished)")
        }
        // It was there once, has expired, and was asked for again without an
        // answer. An old list still has it, so it must not free a place.
        for isSent in [true, false] {
            let (place, ledger) = try world(), update = try journal(place, ledger)
            try install(ledger, [share])
            try begin(update, adding([.widget]))
            do { _ = try ask(ledger, share, nil, portal([], remaining: 1, age: -2), at: now.addingTimeInterval(2)) { _ in if isSent { throw Lost() } else { throw AccountLedger.NotSent() } } }
            catch is Lost {} catch is AccountLedger.NotSent {}
            for age in [1, -1, -2] as [TimeInterval] {
                try rejects(UpdateJournalError.portalUnusable, "list from before another request") {
                    try update.register(at: now.addingTimeInterval(3), portal([share], remaining: 1, age: age)) { _ in try never("old list with it") }
                }
            }
            try rejects(UpdateJournalError.notEnoughAppIDs, "new list without it") { try update.register(at: now.addingTimeInterval(3), portal([], remaining: 1, age: -3)) { _ in try never("place is taken") } }
            if isSent {
                try require(ledger.checkRequests(portal([], age: -4), at: now.addingTimeInterval(4)).isEmpty, "still missing")
                for age in [-3, -4] as [TimeInterval] {
                    try rejects(UpdateJournalError.portalUnusable, "list from before the last look") { try update.register(at: now.addingTimeInterval(5), portal([share], remaining: 1, age: age)) { _ in try never("looked since") } }
                }
            }
            try update.register(at: now.addingTimeInterval(5), portal([share], remaining: 1, age: -5)) { _ in }
            try require(update.next == .checkRegistration(widget), "now it is really there")
        }
        // The rest of the own plan counts as well.
        do {
            let (_, ledger) = try world()
            try install(ledger, [widget, share])
            try rejects(UpdateJournalError.notEnoughAppIDs, "one place for two") { _ = try ask(ledger, widget, [widget, share], portal([], remaining: 1), sent: never) }
            for (name, attempt, flow) in [("unplanned App ID", other, AccountLedger.Flow.bootstrap), ("other attempt", UUID(), .bootstrap), ("other flow", other, .update)] {
                try rejects(UpdateJournalError.wrongStep, name) {
                    _ = try ledger.register(name == "unplanned App ID" ? mine : widget, for: flow, attempt, team: team, wanted: [], at: now, portal([], remaining: 9), never)
                }
            }
            try rejects(UpdateJournalError.wrongStep, "other team") { _ = try ask(ledger, widget, nil, portal([], remaining: 9, team: "OTHER"), sent: never) }
        }

        // A crash between the two files.
        do {
            let place = try folder(), saved = place.appendingPathComponent("update.json")
            do {
                let ledger = try AccountLedger(folder: place), update = try journal(place, ledger)
                try ledger.adopt(keys)
                let empty = Data("{\"schema\":2}".utf8)
                try begin(update, adding([.widget]))
                try empty.write(to: saved)
            }
            do {
                // Planned, but the update was never written down.
                let ledger = try AccountLedger(folder: place), update = try journal(place, ledger)
                try require(update.next == .none && ledger.accepted == newest, "nothing began")
                try install(ledger, [share])
                try require(!ask(ledger, share, nil, portal([], remaining: 1)), "and no place is kept for it")
                _ = try ledger.checkRequests(portal([share], age: -5), at: now.addingTimeInterval(5))
                try begin(update, adding([.widget]))
            }
            let before = try Data(contentsOf: saved)
            do {
                let ledger = try AccountLedger(folder: place), update = try journal(place, ledger), time = now.addingTimeInterval(6)
                try update.register(at: time, portal([share], remaining: 1, age: -6)) { _ in }
                try require(update.checkRegistrations(portal([share, widget], age: -7), at: now.addingTimeInterval(7)) == [widget] && update.next == .stage, "found")
            }
            // The ledger was written, the update was not.
            try before.write(to: saved)
            let ledger = try AccountLedger(folder: place), update = try journal(place, ledger)
            try rejects(UpdateJournalError.portalUnusable, "old list after a crash") { try update.register(at: now.addingTimeInterval(7), portal([share], remaining: 1, age: -6.5)) { _ in try never("crash") } }
            try update.register(at: now.addingTimeInterval(8), portal([share, widget], remaining: 0, age: -8)) { _ in try never("crash") }
            try require(update.next == .stage, "found again without asking")
        }

        // An App ID that expired later may be asked for again.
        do {
            let (_, ledger) = try world()
            try install(ledger, [widget])
            try require(!ask(ledger, widget, nil, portal([], remaining: 1)), "asked")
            _ = try ledger.checkRequests(portal([widget], age: -5), at: now.addingTimeInterval(5))
            try require(ask(ledger, widget, nil, portal([widget], remaining: 0, age: -3), at: now.addingTimeInterval(5), sent: never), "an older list that has it is enough")
            try rejects(UpdateJournalError.portalUnusable, "but forgets nothing") { _ = try ask(ledger, widget, nil, portal([], remaining: 1, age: -4), at: now.addingTimeInterval(5), sent: never) }
            var sent = 0
            try require(!ask(ledger, widget, nil, portal([], remaining: 1, age: -9), at: now.addingTimeInterval(9)) { _ in sent += 1 } && sent == 1, "expired and asked again")
        }

        // Both flows follow the same newest release and key list.
        do {
            let (place, ledger) = try world(), update = try journal(place, ledger)
            let old = AcceptedRelease(sequence: 11, digest: newest.digest, publisher: newest.publisher), changed = AcceptedRelease(sequence: 12, digest: "x", publisher: newest.publisher)
            try begin(update, plan())
            for value in [old, changed] { try rejects(UpdateJournalError.staleRelease, "older for the other flow") { try ledger.begin(.bootstrap, other, value, team: team, identifiers: []) } }
            try require(ledger.keys == update.keys && ledger.accepted == newest, "shared")
        }

        // The other flow accepts a newer release while this one waits.
        for step in ["register", "stage", "install"] {
            let (place, ledger) = try world(), update = try journal(place, ledger)
            try begin(update, step == "register" ? adding([.widget]) : plan())
            if step == "install" { try update.stage(at: now) { _ in } }
            let before = update.attempt, saved = try backup(update.attempt?.backup.id)
            try ledger.begin(.bootstrap, other, AcceptedRelease(sequence: 13, digest: "newer", publisher: newest.publisher), team: team, identifiers: [])
            try rejects(UpdateJournalError.staleRelease, step + " with an older release") {
                switch step {
                case "register": try update.register(at: now, portal([], remaining: 9)) { _ in try never(step) }
                case "stage": try update.stage(at: now) { _ in try never(step) }
                default: try update.install(boot: "one", at: now, backup: saved) { _ in try never(step); return true }
                }
            }
            try require(update.attempt == before, step + ": nothing written")
            try update.abandon()
        }
        do {
            let (place, ledger) = try world(), update = try journal(place, ledger)
            try ledger.begin(.bootstrap, other, AcceptedRelease(sequence: 11, digest: "older", publisher: newest.publisher), team: team, identifiers: [widget])
            try begin(update, plan())
            try rejects(UpdateJournalError.staleRelease, "installation of an older release") { _ = try ask(ledger, widget, nil, portal([], remaining: 9), sent: never) }
        }

        // Storage.
        do {
            let place = try folder(), file = place.appendingPathComponent("account.json")
            do {
                let ledger = try AccountLedger(folder: place)
                try rejects(UpdateJournalError.busy, "second owner") { _ = try AccountLedger(folder: place) }
                try install(ledger, [widget])
                _ = try ask(ledger, widget, nil, portal([], remaining: 1))
            }
            try require(AccountLedger(folder: place).isOpen(widget, team), "remembered")
            let saved = try Data(contentsOf: file), text = String(decoding: saved, as: UTF8.self)
            for (name, data) in [("empty", Data()), ("cut short", saved.dropLast(9)), ("too large", Data(repeating: 0x20, count: AccountLedger.maxBytes + 1)),
                                 ("newer schema", Data(text.replacingOccurrences(of: "\"schema\":1", with: "\"schema\":2").utf8))] {
                try data.write(to: file)
                try rejects(UpdateJournalError.unreadable, name) { _ = try AccountLedger(folder: place) }
            }
            try manager.removeItem(at: file)
            try manager.createSymbolicLink(at: file, withDestinationURL: place.appendingPathComponent("elsewhere"))
            try rejects(UpdateJournalError.unreadable, "link") { _ = try AccountLedger(folder: place) }
            // Not written down, not asked.
            let gone = try folder(), ledger = try AccountLedger(folder: gone)
            try install(ledger, [widget])
            try manager.removeItem(at: gone)
            try rejects(UpdateJournalError.unreadable, "cannot be saved") { _ = try ask(ledger, widget, nil, portal([], remaining: 1), sent: never) }
            try require(!ledger.isOpen(widget, team), "nothing was asked")
        }
        print("PASS: shared account ledger")
    }
}
