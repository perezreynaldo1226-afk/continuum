import Foundation

extension UpdateContractTests {
    static func schedules() throws {
        typealias Schedule = RenewalSchedule
        let hour = Schedule.hour, day = 24 * hour
        func at(_ hours: Double) -> Date { now.addingTimeInterval(hours * hour) }
        func me(_ left: Double, _ last: Schedule.Attempt? = nil) -> Schedule.App { .init(id: "me", isManager: true, expiry: at(left), last: last) }
        func other(_ left: Double?, _ id: String = "a", _ choice: Schedule.Choice = .automatic, running: Bool = false, _ last: Schedule.Attempt? = nil) -> Schedule.App {
            .init(id: id, choice: choice, expiry: left.map(at), isRunning: running, last: last)
        }
        func tried(_ hours: Double, _ report: Schedule.Report, before: Double, failures: Int = 1) -> Schedule.Attempt {
            .init(startedAt: at(hours), previousExpiry: at(before), report: report, failures: failures)
        }
        func ask(_ apps: [Schedule.App], _ trigger: Schedule.Trigger = .opened, _ change: (inout Schedule.Conditions) -> Void = { _ in }) -> Schedule.Answer {
            var conditions = Schedule.Conditions()
            change(&conditions)
            return Schedule(apps: apps, conditions: conditions).next(trigger, at: now)
        }
        func expect(_ answer: Schedule.Answer, _ decision: Schedule.Decision, _ name: String) throws { try require(answer.decision == decision, "\(name): \(answer)") }

        // When, and in which order.
        try expect(ask([me(73), other(49)]), .wait(.notDue), "not every day")
        try require(ask([me(73), other(49)]).lookAgain == at(1), "look again when the first one is due")
        try expect(ask([me(72), other(1)]), .renew("me"), "the manager first")
        try expect(ask([me(100), other(40, "b"), other(30)]), .renew("a"), "then what ends first")
        try expect(ask([me(100), other(60)]), .wait(.notDue), "two days are enough")
        try expect(ask([me(100), other(60)]) { $0.longestGap = 12 * hour }, .renew("a"), "earlier if chances are rare")
        try expect(ask([me(100), other(73)]) { $0.longestGap = 30 * day }, .wait(.notDue), "but not without a limit")
        try expect(ask([me(-1)]), .renew("me"), "expired and still open")

        // Choices.
        try expect(ask([me(100), other(1, "a", .paused)]), .wait(.notDue), "paused")
        try expect(ask([.init(id: "me", isManager: true, choice: .paused, expiry: at(5))]), .renew("me"), "the manager cannot be paused")
        let unreadable = ask([me(100), other(1, "a", .unreadable), other(2, "b")])
        try require(unreadable.decision == .renew("b") && unreadable.problems == [.unreadableChoice("a")], "an unreadable choice stops only that app")
        try expect(ask([me(10)]) { $0.isAllowed = false }, .wait(.notAllowed), "not without agreeing")
        try expect(ask([me(100)], .user(["me"], at: now)) { $0.isAllowed = false }, .renew("me"), "the user can always ask")
        try expect(ask([me(100), other(1, "a", .paused)], .user(["a"], at: now)), .wait(.notDue), "resume it first")
        try expect(ask([me(100, tried(0.1, .success, before: 100))], .user(["me"], at: now)), .wait(.notDue), "once for each tap")
        let place = Schedule.App(id: "a", expiry: at(1), needsAppIDs: true)
        for trigger in [Schedule.Trigger.background, .user(["a"], at: now)] { try expect(ask([me(100), place], trigger), .ask(.needsAppIDs("a")), "App IDs are not asked for here") }

        // Nothing is sent while something else may still be going on, not even if the user asks.
        for trigger in [Schedule.Trigger.opened, .background, .shortcut, .user(["me"], at: now)] {
            try expect(ask([me(1)], trigger) { $0.fence = .unresolved }, .ask(.checkLastRenewal), "unknown result")
            try expect(ask([me(1)], trigger) { $0.fence = .busy }, .wait(.busy), "busy")
            try expect(ask([me(1)], trigger) { $0.isChanging = true }, .wait(.changing), "update not finished")
            try expect(ask([me(1)], trigger) { $0.fence = .guestOpen }, .ask(.closeApps), "open apps are not closed")
            try expect(ask([me(1)], trigger) { $0.isPaired = false }, .ask(.pairAgain), "pairing")
            try expect(ask([me(1)], trigger) { $0.isSignedIn = false }, .ask(.signInAgain), "signed out")
            for network in [Schedule.Network.offline, .signInPage, .vpnConflict, .cellular] {
                try expect(ask([me(1)], trigger) { $0.network = network }, .wait(.network(network)), "network \(network)")
            }
        }
        try expect(ask([me(100)]) { $0.fence = .unresolved }, .ask(.checkLastRenewal), "an unknown result is shown at once")
        try expect(ask([me(60)]) { $0.fence = .guestOpen }, .wait(.guestOpen), "no need to disturb yet")
        for (trigger, works) in [(Schedule.Trigger.opened, true), (.user(["me"], at: now), true), (.background, false), (.shortcut, false)] {
            try expect(ask([me(1)], trigger) { $0.network = .cellular; $0.allowsCellular = true }, works ? .renew("me") : .wait(.network(.cellular)), "mobile data \(trigger)")
        }
        try expect(ask([me(1), other(2, "a", running: true)], .user([], at: now)), .wait(.notDue), "asked for nothing")
        try expect(ask([me(100), other(2, "a", running: true), other(3, "b")]), .renew("b"), "a running app waits")

        // Failures. 15 minutes, twice as long each time, at most 6 hours, or 1 on the last day.
        for (failures, left, wait) in [(1, 40.0, 0.25), (3, 40, 1), (6, 40, 6), (500, 40, 6), (0, 40, 0.25), (500, 20, 1)] {
            for (ago, isReady) in [(wait - 0.01, false), (wait, true)] {
                try expect(ask([me(left, tried(-ago, .failure, before: left, failures: failures))]), isReady ? .renew("me") : .wait(.retry), "\(failures) failures, \(ago) hours ago")
            }
        }
        let waiting = [me(40, tried(-0.1, .none, before: 40))]
        try require(abs(ask(waiting).lookAgain!.timeIntervalSince(at(0.15))) < 1, "look again when it may be tried")
        try expect(ask(waiting, .user(["me"], at: now)), .renew("me"), "the user need not wait")
        try expect(ask([me(40, tried(-0.1, .failure, before: 40)), other(30)]), .renew("a"), "others go on")

        // A report is not a renewal.
        let same = [me(40, tried(-9, .success, before: 40))]
        try expect(ask(same), .ask(.unverified("me")), "reported, but the date is the old one")
        try expect(ask(same, .user(["me"], at: now)), .renew("me"), "the user may repeat it")
        try expect(ask([me(20, tried(-2, .success, before: 10))]), .wait(.notDue), "a short profile is not renewed again and again")
        try expect(ask([me(20, tried(-24, .success, before: 10))]), .renew("me"), "but the next day")
        try expect(ask([me(100), other(nil)]), .ask(.unknownExpiry("a")), "no date")
        try expect(ask([me(40, tried(5, .failure, before: 40))]), .ask(.checkClock), "the clock was set back")
        try expect(ask([me(40, tried(5, .failure, before: 40))], .user(["me"], at: at(6))), .renew("me"), "the user can go on")
        // Replaced itself and was stopped: no report, and the new copy has the new date.
        let replaced = tried(-1, .none, before: 30)
        try require(Schedule.isRenewed(replaced, expiry: at(160)) && !Schedule.isRenewed(replaced, expiry: at(30)) && !Schedule.isRenewed(replaced, expiry: nil), "only a new date counts")
        try expect(ask([me(160, replaced)]), .wait(.notDue), "not again after the restart")

        // Warnings.
        let alerts = Schedule(apps: [me(30), other(100, "a"), other(100, "b", .paused), other(nil, "c")], conditions: .init()).alerts(at: now)
        try require(alerts.filter { $0.app == "me" } == [.init(app: "me", kind: .lastDay, at: at(6)), .init(app: "me", kind: .lastHours, at: at(24)), .init(app: "me", kind: .expired, at: at(30))], "only what is ahead")
        try require(alerts.filter { $0.app == "a" }.count == 4 && Set(alerts.map(\.app)) == ["me", "a"], "every app that should live")

        // Sixty days. The profile lives for seven.
        func live(_ name: String, every: Double, network: (Double) -> Schedule.Network, fails: (Int) -> Bool = { _ in false }) throws -> (renewals: Int, attempts: Int, lowest: Double) {
            var expiry = ["me": 168.0, "a": 168.0], last: [String: Schedule.Attempt] = [:], renewals = 0, attempts = 0, lowest = 168.0, time = 0.0
            while time < 60 * 24 {
                lowest = min(lowest, expiry.values.min()! - time)
                guard lowest > 0 else { return (renewals, attempts, lowest) }
                var steps = 0
                while true {
                    steps += 1
                    try require(steps < 10, name + ": ends")
                    var conditions = Schedule.Conditions()
                    conditions.network = network(time)
                    conditions.longestGap = every * hour
                    let schedule = Schedule(apps: ["me", "a"].map { .init(id: $0, isManager: $0 == "me", expiry: at(expiry[$0]!), last: last[$0]) }, conditions: conditions)
                    guard case .renew(let id) = schedule.next(.background, at: at(time)).decision else { break }
                    attempts += 1
                    let failed = fails(attempts)
                    last[id] = .init(startedAt: at(time), previousExpiry: at(expiry[id]!), report: failed ? .failure : .success, failures: failed ? (last[id].map { $0.report == .success ? 0 : $0.failures } ?? 0) + 1 : 0)
                    if !failed { expiry[id] = time + 168; renewals += 1 }
                }
                time += every
            }
            return (renewals, attempts, lowest)
        }
        // About every four days for one app: 15 each, not 60.
        let often = try live("often", every: 1, network: { _ in .ready })
        try require(often.renewals <= 28 && often.lowest >= 47, "often: \(often)")
        let rare = try live("rare", every: 30, network: { _ in .ready })
        try require(rare.lowest > 24 && rare.renewals <= 32, "rare: \(rare)")
        // Two days of every five without a usable network.
        let away = try live("away", every: 3, network: { Int($0 / 24) % 5 < 2 ? .offline : .ready })
        try require(away.lowest > 0, "away: \(away)")
        // Two of three attempts fail.
        let failing = try live("failing", every: 0.5, network: { _ in .ready }, fails: { $0 % 3 != 0 })
        try require(failing.lowest > 40 && failing.attempts <= 3 * failing.renewals + 2, "failing: \(failing)")
        let never = try live("never", every: 0.5, network: { _ in .ready }, fails: { _ in true })
        try require(never.renewals == 0 && never.attempts < 120, "never: \(never)")
        print("PASS: renewal schedule (60 days: \(often.renewals) renewals, lowest \(Int(often.lowest)) h; rare chances \(Int(rare.lowest)) h; away \(Int(away.lowest)) h)")
    }
}
