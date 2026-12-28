import Foundation

private func check(_ condition: Bool, _ name: String, line: Int = #line) {
    guard condition else { fatalError("line \(line): \(name)") }
    print("PASS: " + name)
}

private struct Offline: Error {}
private struct Lost: Error {}

// One account, and every app that asks it for something.
private final class Account: @unchecked Sendable {
    static let team = "TEAM123456"
    let folder: URL
    var limit: Int? = 10
    var ids: [String] = []
    var time = Date(timeIntervalSince1970: 2_000_000_000)
    var asked: [String] = []
    var lists = 0
    var pauses = 0
    var answer: (String) async throws -> Void = { _ in }
    var whileListing: () async throws -> Void = {}
    var name: (String) -> String = { $0 }

    init(_ work: URL) throws {
        folder = work.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func ledger<T>(_ body: (AccountLedger) throws -> T) throws -> T { try body(AccountLedger(folder: folder)) }
    func isOpen(_ identifier: String) throws -> Bool { try ledger { $0.isOpen(identifier, Self.team) } }

    func add(_ identifier: String, team: String = Account.team) async throws -> String {
        try await ContinuumAppIDRequests<String>(
            folder: folder, limit: limit, name: { $0 }, now: { [self] in time += 1; return time },
            list: { [self] in
                lists += 1
                let found = ids
                try await whileListing()
                return found
            },
            didNothing: { $0 is Offline },
            ask: { [self] in
                asked.append(identifier)
                try await answer(identifier)
                if !ids.contains(identifier) { ids.append(identifier) }
                return name(identifier)
            },
            pause: { [self] in pauses += 1 }
        ).add(identifier, team: team)
    }

    func checkAgain(team: String = Account.team) async throws -> (found: [String], open: [String]) {
        try await ContinuumAppIDRequests<String>(
            folder: folder, limit: limit, name: { $0 }, now: { [self] in time += 1; return time },
            list: { [self] in
                lists += 1
                let found = ids
                try await whileListing()
                return found
            },
            didNothing: { _ in false },
            ask: { check(false, "check again sent a request"); return "" },
            pause: { [self] in pauses += 1 }
        ).checkAgain(team: team)
    }

    func error(_ identifier: String) async -> ContinuumAppIDError? {
        do { _ = try await add(identifier); return nil } catch { return error as? ContinuumAppIDError }
    }
}

@main
struct AppIDRequestTests {
    static func main() async throws {
        let work = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        func account() throws -> Account { try Account(work) }
        let release = AcceptedRelease(sequence: 1, digest: "d", publisher: "p")

        // One after the other, as for an app with extensions.
        var a = try account()
        for id in ["app", "app.one", "app.two"] { _ = try await a.add(id) }
        check(a.asked == ["app", "app.one", "app.two"] && a.lists == 3, "each once, after a new look at the account")
        check(try !a.isOpen("app.two"), "answered")
        check(try await a.add("APP") == "app" && a.asked.count == 3, "what is there is not asked for")
        a.ids = []
        _ = try await a.add("app")
        check(a.asked.count == 4, "asked for again after it expired")

        // Without an answer it is only looked for.
        a = try account()
        a.answer = { _ in throw Lost() }
        do { _ = try await a.add("app"); check(false, "lost") } catch is Lost {}
        check(try a.isOpen("app"), "without an answer it stays open")
        for _ in 0..<3 { check(await a.error("app") == .unanswered("app"), "not sent again") }
        check(a.asked == ["app"], "asked once")
        a.answer = { _ in }
        check(try await a.add("other") == "other", "another app goes on")
        a.ids.append("app")
        check(try await a.add("app") == "app" && a.asked == ["app", "other"], "found later")
        check(try !a.isOpen("app"), "and settled")

        // The account answered with something else.
        a = try account()
        a.name = { _ in "else" }
        _ = try await a.add("app")
        check(try a.isOpen("app"), "another App ID is no answer")

        // Certainly never sent, or refused.
        a = try account()
        a.answer = { _ in throw Offline() }
        do { _ = try await a.add("app"); check(false, "offline") } catch is Offline {}
        check(try !a.isOpen("app"), "nothing is open")
        a.answer = { _ in }
        _ = try await a.add("app")
        check(a.asked == ["app", "app"], "sent again after a new look")

        // The last places.
        a = try account()
        a.ids = (0..<9).map(String.init)
        try a.ledger { try $0.begin(.update, UUID(), release, team: Account.team, identifiers: ["continuum.new"]) }
        check(await a.error("app") == .noPlace && a.asked.isEmpty, "the update keeps its place")
        check(try await a.add("continuum.new") == "continuum.new", "which it can use")
        check(await a.error("app") == .noPlace && a.asked.count == 1, "the account is full")
        a.ids = (0..<9).map(String.init)
        try a.ledger { try $0.keepPlan(of: .update, only: nil) }
        a.answer = { _ in throw Lost() }
        do { _ = try await a.add("app"); check(false, "lost") } catch is Lost {}
        check(await a.error("second") == .noPlace, "an open request may still take the last place")
        check(try await a.add("0") == "0", "what exists needs none")
        a = try account()
        a.limit = nil
        a.ids = (0..<50).map(String.init)
        _ = try await a.add("app")
        check(a.asked == ["app"], "no limit for a paid account")

        // A list from before something else was asked for does not count.
        a = try account()
        let b = a
        b.whileListing = {
            b.whileListing = {}
            _ = try await b.add("first")
        }
        _ = try await b.add("app")
        check(b.asked == ["first", "app"] && b.lists == 3 && b.pauses == 1, "looks again")
        a = try account()
        let d = a
        d.whileListing = {
            d.whileListing = {}
            d.answer = { _ in throw Lost() }
            _ = try? await d.add("first")
            d.answer = { _ in }
        }
        _ = try await d.add("app")
        check(d.asked == ["first", "app"] && d.lists == 3 && d.pauses == 1, "also when the other has no answer")
        // An update that uses the ledger right now.
        a = try account()
        var held: AccountLedger? = try AccountLedger(folder: a.folder)
        check(await a.error("app") == .busy && a.asked.isEmpty && a.pauses == 5, "waits for a while, and asks for nothing")
        check(held != nil, "held")
        held = nil
        _ = try await a.add("app")
        // Something that cannot be read must not count as nothing.
        a = try account()
        try Data("{".utf8).write(to: a.folder.appendingPathComponent("account.json"))
        do { _ = try await a.add("app"); check(false, "damaged") } catch UpdateJournalError.unreadable {}
        check(a.asked.isEmpty, "nothing is asked for when the record is damaged")

        // Check Again only looks.
        a = try account()
        check(try await a.checkAgain().open.isEmpty, "nothing to look for")
        a.answer = { _ in throw Lost() }
        for id in ["app", "other"] { do { _ = try await a.add(id); check(false, "lost") } catch is Lost {} }
        a.answer = { _ in }
        for _ in 0..<3 {
            let result = try await a.checkAgain()
            check(result.found.isEmpty && result.open == ["app", "other"], "still open, however often it is looked for")
        }
        check(try await a.checkAgain(team: "OTHER").open.isEmpty, "another account sees none of it")
        a.ids.append("app")
        let result = try await a.checkAgain()
        check(result.found == ["app"] && result.open == ["other"] && a.asked == ["app", "other"], "found, and nothing was sent")
        check(await a.error("other") == .unanswered("other"), "the other one is still not sent again")
        check(try await a.add("app") == "app" && a.asked.count == 2, "the app can go on")
        let e = a
        e.ids = ["app", "APP"]
        do { _ = try await e.checkAgain(); check(false, "ambiguous") } catch ContinuumAppIDError.busy {}
        check(try e.isOpen("other"), "a list that cannot be right settles nothing")

        // Written down before it is sent.
        a = try account()
        let c = a
        c.answer = { id in check(try c.isOpen(id), "on disk first") }
        _ = try await c.add("app")

        print("All App ID request tests passed.")
    }
}
