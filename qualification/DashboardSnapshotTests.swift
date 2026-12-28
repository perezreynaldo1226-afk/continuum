import Foundation

@main
struct DashboardSnapshotTests {
    typealias Snapshot = ContinuumDashboardSnapshot
    enum Failure: Error { case assertion(String) }
    static func reject(_ name: String, _ block: () throws -> Void) throws {
        do { try block() } catch { print("PASS: " + name); return }
        throw Failure.assertion(name)
    }
    static func require(_ condition: Bool, _ name: String) throws {
        guard condition else { throw Failure.assertion(name) }
        print("PASS: " + name)
    }

    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let path = root.appendingPathComponent(Snapshot.filename)
        let now = Date(timeIntervalSince1970: 1_000_000)
        func read() throws -> Snapshot { try Snapshot.read(root: root, now: now) }

        // Schema 1, exactly as an older store writes it.
        func old(schema: Int = 1, date: Date = now, active: Int = 2, inactive: Int = 1,
                 paused: Int = 1, unreadable: Int = 0) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "schema": schema, "generatedAt": date.timeIntervalSinceReferenceDate,
                "activeNativeRecords": active, "inactiveNativeRecords": inactive, "pausedNativeRecords": paused,
                "unreadablePreferences": unreadable, "earliestReportedExpiry": now.addingTimeInterval(500).timeIntervalSinceReferenceDate
            ])
        }
        try old().write(to: path)
        let first = try read()
        try require(first.activeNativeRecords == 2 && first.pausedNativeRecords == 1, "valid advisory summary")
        try require(first.apps == nil && first.history == nil, "older summary names no apps and no history")
        for (label, bytes) in [
            ("older summary claiming schema 2", try old(schema: 2)),
            ("wrong schema", try old(schema: 3)),
            ("future timestamp", try old(date: now.addingTimeInterval(61))),
            ("negative count", try old(active: -1)),
            ("inconsistent count", try old(paused: 4)),
            ("excess count", try old(active: 10001)),
            ("malformed", Data("not JSON".utf8)),
            ("oversized older summary", try old() + Data(repeating: 0x20, count: 8193)),
            ("oversized", Data(repeating: 0, count: Snapshot.maxBytes + 1))
        ] {
            try bytes.write(to: path)
            try reject(label) { _ = try read() }
        }

        // Schema 2.
        func app(_ id: String, _ name: String = "App", active: Bool = true, expiry: TimeInterval? = 500,
                 renewal: Snapshot.Renewal = .automatic) -> Snapshot.App {
            Snapshot.App(id: id, name: name, active: active, reportedExpiry: expiry.map(now.addingTimeInterval), renewal: renewal)
        }
        func record(_ start: TimeInterval, _ outcomes: [String: Snapshot.Outcome]) -> Snapshot.Record {
            Snapshot.Record(id: UUID(), startedAt: now.addingTimeInterval(start), outcomes: outcomes)
        }
        try Snapshot.make(apps: [
            app("later", expiry: 900), app("off", active: false, expiry: 1, renewal: .paused),
            app("soon", "Bad\nName", expiry: 100, renewal: .unreadable), app("undated", expiry: nil, renewal: .required)
        ], records: [
            record(-300, ["soon": .reportedSuccess, "later": .reportedFailure]),
            record(-100, ["soon": .noResult]),
            record(-200, ["later": .reportedSuccess])
        ], unreadableRecords: 1, now: now).write(root: root)
        let second = try read()
        try require(second.schema == 2 && second.apps?.map(\.id) == ["soon", "later", "undated", "off"], "active apps by expiry, then inactive")
        try require(second.activeNativeRecords == 3 && second.inactiveNativeRecords == 1 && second.pausedNativeRecords == 1
                    && second.unreadablePreferences == 1 && second.omittedApps == 0, "counts match the list")
        try require(second.earliestReportedExpiry == now.addingTimeInterval(100), "inactive expiry is not the earliest")
        try require(second.apps?[0].name == "Bad Name", "control characters removed from names")
        try require(second.apps?[0].lastAttempt == .init(startedAt: now.addingTimeInterval(-100), outcome: .noResult), "missing result is not reported as renewed")
        try require(second.apps?[1].lastAttempt?.outcome == .reportedSuccess && second.apps?[2].lastAttempt == nil, "latest attempt per app")
        try require(second.history?.entries.map(\.startedAt) == [-100, -200, -300].map(now.addingTimeInterval), "history newest first")
        let oldest = second.history?.entries.last
        try require(oldest?.succeeded == 1 && oldest?.failed == 1 && oldest?.noResult == 0 && second.history?.unreadable == 1, "history counts")

        try Snapshot.make(apps: [], records: nil, now: now).write(root: root)
        let unknown = try read()
        try require(unknown.apps?.isEmpty == true && unknown.history == nil, "unreadable history differs from empty history")
        try Snapshot.make(apps: [], records: [], now: now).write(root: root)
        try require(try read().history?.entries.isEmpty == true, "empty history")
        try Snapshot.make(apps: [app("a")], records: [record(10, ["a": .reportedSuccess])], now: now).write(root: root)
        let ahead = try read()
        try require(ahead.history?.entries.isEmpty == true && ahead.history?.unreadable == 1 && ahead.apps?[0].lastAttempt == nil, "attempt dated in the future is not shown as history")

        // Limits, at their worst case.
        let long = String(repeating: "\u{1F468}\u{200D}\u{1F469}", count: 200)
        let many = (0..<Snapshot.maxApps + 36).map { app(String(repeating: "\"", count: 250) + String($0), long, expiry: Double($0)) }
        try Snapshot.make(apps: many + [app(""), app(String(repeating: "x", count: 257)), app("inactive", " \n ", active: false)],
                          records: (0..<Snapshot.maxEntries + 5).map { record(-Double($0), [many[0].id: .reportedFailure]) }, now: now).write(root: root)
        let full = try read()
        try require(full.apps?.count == Snapshot.maxApps && full.omittedApps == 39 && full.apps?[0].id == many[0].id, "bounded list keeps the earliest expiry")
        try require(full.history?.entries.count == Snapshot.maxEntries, "bounded history")
        try Snapshot.make(apps: [app("twin", expiry: 5), app("twin", expiry: 9), app("blank", "\n")], records: [], now: now).write(root: root)
        let twins = try read()
        try require(twins.apps?.map(\.name) == ["App", "App"] && twins.omittedApps == 1 && twins.apps?.contains { $0.name.isEmpty } == false, "repeated identifier listed once, blank name replaced")

        // A reader does not trust the writer.
        func mutated(_ change: (inout [String: Any]) -> Void) throws {
            try Snapshot.make(apps: [app("a"), app("b", active: false)], records: [record(-1, ["a": .reportedSuccess])], now: now).write(root: root)
            var object = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [String: Any]
            change(&object)
            try JSONSerialization.data(withJSONObject: object).write(to: path)
        }
        func changeApp(_ key: String, _ value: Any) -> (inout [String: Any]) -> Void {
            { object in
                var apps = object["apps"] as! [[String: Any]]
                apps[0][key] = value
                object["apps"] = apps
            }
        }
        func changeEntry(_ key: String, _ value: Any) -> (inout [String: Any]) -> Void {
            { object in
                var history = object["history"] as! [String: Any], entries = history["entries"] as! [[String: Any]]
                entries[0][key] = value
                history["entries"] = entries
                object["history"] = history
            }
        }
        let tomorrow = now.addingTimeInterval(86_400).timeIntervalSinceReferenceDate
        try mutated { _ in }
        try require(try read().apps?.count == 2, "unchanged summary accepted")
        for (label, change) in [
            ("schema 1 with an app list", { $0["schema"] = 1 }),
            ("missing app list", { $0["apps"] = nil }),
            ("list exceeds active count", { $0["activeNativeRecords"] = 0; $0["inactiveNativeRecords"] = 2 }),
            ("list exceeds inactive count", { $0["activeNativeRecords"] = 2; $0["inactiveNativeRecords"] = 0 }),
            ("uncounted pause", changeApp("renewal", "paused")),
            ("uncounted unreadable preference", changeApp("renewal", "unreadable")),
            ("unknown renewal state", changeApp("renewal", "verified")),
            ("repeated app", changeApp("id", "b")),
            ("empty identifier", changeApp("id", "")),
            ("long identifier", changeApp("id", String(repeating: "x", count: 257))),
            ("empty name", changeApp("name", "")),
            ("long name", changeApp("name", String(repeating: "x", count: 81))),
            ("future attempt", changeApp("lastAttempt", ["startedAt": tomorrow, "outcome": "reportedSuccess"])),
            ("future history", changeEntry("startedAt", tomorrow)),
            ("negative history count", changeEntry("failed", -1)),
            ("empty history entry", changeEntry("succeeded", 0)),
            ("too many apps", { object in
                object["activeNativeRecords"] = 65
                let one = (object["apps"] as! [[String: Any]])[0]
                object["apps"] = (0..<65).map { index in one.merging(["id": "app\(index)"]) { $1 } }
            }),
            ("too much history", { object in
                var history = object["history"] as! [String: Any]
                let one = (history["entries"] as! [[String: Any]])[0]
                history["entries"] = (0..<21).map { _ in one.merging(["id": UUID().uuidString]) { $1 } }
                object["history"] = history
            }),
            ("repeated history entry", { object in
                var history = object["history"] as! [String: Any]
                let entries = history["entries"] as! [[String: Any]]
                history["entries"] = entries + entries
                object["history"] = history
            }),
            ("negative unreadable history", { object in
                var history = object["history"] as! [String: Any]
                history["unreadable"] = -1
                object["history"] = history
            })
        ] as [(String, (inout [String: Any]) -> Void)] {
            try mutated(change)
            try reject(label) { _ = try read() }
        }

        // Only a regular file is a summary.
        func refused(_ name: String) throws {
            do { _ = try read() } catch let error as CocoaError where error.code == .fileReadCorruptFile {
                print("PASS: " + name)
                return
            } catch { throw Failure.assertion(name + ": \(error)") }
            throw Failure.assertion(name)
        }
        try old().write(to: path)
        let elsewhere = root.appendingPathComponent("elsewhere.json")
        try FileManager.default.moveItem(at: path, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: elsewhere)
        try reject("symbolic link") { _ = try read() }
        try FileManager.default.removeItem(at: path)
        try reject("missing file") { _ = try read() }
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        try refused("folder")
        try FileManager.default.removeItem(at: path)
        // A pipe nobody writes to must be refused at once, not waited for.
        try require(mkfifo(path.path, 0o600) == 0, "pipe created")
        try refused("pipe")
        try FileManager.default.removeItem(at: path)

        // Valid JSON of exactly the limit is read whole; one byte more is not.
        try mutated { _ in }
        let valid = try Data(contentsOf: path)
        try (valid + Data(repeating: 0x20, count: Snapshot.maxBytes - valid.count)).write(to: path)
        try require(try read().schema == 2, "largest allowed file is read completely")
        try (valid + Data(repeating: 0x20, count: Snapshot.maxBytes - valid.count + 1)).write(to: path)
        try reject("one byte over the limit") { _ = try read() }

        // The file is replaced while it is read: always one whole version.
        let small = try old()
        let writer = Thread { while !Thread.current.isCancelled {
            try? small.write(to: path, options: .atomic)
            try? valid.write(to: path, options: .atomic)
        } }
        try small.write(to: path, options: .atomic)
        writer.start()
        defer { writer.cancel() }
        for _ in 0..<2_000 { _ = try read() }
        print("PASS: replaced while being read")
    }
}
