import Foundation

@main
struct JournalTests {
    enum Failure: Error { case assertion(String) }
    static func require(_ condition: Bool, _ name: String) throws {
        guard condition else { throw Failure.assertion(name) }
    }
    static func rejects(_ name: String, _ action: () throws -> Void) throws {
        do { try action() } catch { return }
        throw Failure.assertion(name)
    }
    static func main() throws {
        let args = CommandLine.arguments
        let mode = args[1]
        let directory = URL(fileURLWithPath: args[2], isDirectory: true)
        let j = ContinuumRefreshJournal(directory: directory)
        let target = ContinuumRefreshJournal.Target(originalID: "test.app", installedID: "test.app.signed",
                                                    previousExpiry: Date(timeIntervalSince1970: 100))
        switch mode {
        case "begin":
            let empty = try j.scan()
            try require(empty.unfinished == 0, "new journal")
            let none = try j.recent(limit: 5)
            try require(none.attempts.isEmpty && none.unreadable == 0, "new journal has no history")
            try rejects("reject empty") { _ = try j.begin(targets: []) }
            try rejects("reject duplicate") { _ = try j.begin(targets: [target, target]) }
            _ = try j.begin(targets: [target])
            // Return without completing the attempt; next process must find it.
        case "recover":
            let pending = try j.scan()
            try require(pending.unfinished == 1 && pending.reportedUnverified == 0, "reopened pending")
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let attempt = try JSONDecoder().decode(ContinuumRefreshJournal.Attempt.self, from: Data(contentsOf: files[0]))
            try require(attempt.targets.first?.previousExpiry == target.previousExpiry, "prior expiry preserved")
            try require(attempt.reports == nil, "no invented success")
        case "report":
            let a = try j.begin(targets: [target])
            try rejects("missing outcome map") { try j.record(a, reports: [:]) }
            try j.record(a, reports: [target.originalID: .reportedSuccess])
            try rejects("duplicate report") { try j.record(a, reports: [target.originalID: .reportedFailure]) }
            let b = try j.begin(targets: [target])
            try j.record(b, reports: [target.originalID: .missingResult])
            let c = try j.begin(targets: [target])
            try j.record(c, reports: [target.originalID: .reportedFailure])
        case "check":
            let state = try j.scan()
            try require(state.unfinished == 1 && state.reportedUnverified == 3, "all reports are unverified")
            // One record is oldest by write time but newest by start time.
            let names = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for (index, url) in names.enumerated() {
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000 + Double(index))], ofItemAtPath: url.path)
            }
            let all = try j.recent(limit: 10)
            try require(all.attempts.count == 4 && all.unreadable == 0, "history reads every record")
            try require(all.attempts.map(\.startedAt) == all.attempts.map(\.startedAt).sorted(by: >), "history newest first")
            try require(all.attempts.filter { $0.reports == nil }.count == 1, "history keeps unfinished attempts")
            let bounded = try j.recent(limit: 2)
            try require(Set(bounded.attempts.map { $0.id.uuidString + ".json" }) == Set(names.suffix(2).map(\.lastPathComponent)), "history bounded to the latest writes")
            let zero = try j.recent(limit: 0)
            try require(zero.attempts.isEmpty && zero.unreadable == 0, "empty limit")
            try Data("malformed".utf8).write(to: directory.appendingPathComponent("bad.json"))
            let corrupt = try j.scan()
            try require(corrupt.unfinished == 1 && corrupt.reportedUnverified == 3 && corrupt.unreadable == 1, "corruption visible")
            let oversizedURL = directory.appendingPathComponent(UUID().uuidString + ".json")
            try Data(repeating: 0x20, count: 1_048_577).write(to: oversizedURL)
            let linkTarget = directory.appendingPathComponent("link-target.txt")
            try Data("{}".utf8).write(to: linkTarget)
            let symlinkURL = directory.appendingPathComponent(UUID().uuidString + ".json")
            try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: linkTarget)
            let hardened = try j.scan()
            try require(hardened.unfinished == 1 && hardened.reportedUnverified == 3 && hardened.unreadable == 3, "oversized and symlink records unreadable")
            let mixed = try j.recent(limit: 10)
            try require(mixed.attempts.count == 4 && mixed.unreadable == 3, "history reports unreadable records")
            let altered = try j.begin(targets: [target])
            let otherTarget = ContinuumRefreshJournal.Target(originalID: "test.other", installedID: "test.other.signed",
                                                             previousExpiry: target.previousExpiry)
            let alteredURL = directory.appendingPathComponent(altered.id.uuidString + ".json")
            let alteredTargets = ContinuumRefreshJournal.Attempt(schema: altered.schema, id: altered.id,
                                                                 startedAt: altered.startedAt, targets: [otherTarget], reports: nil)
            try JSONEncoder().encode(alteredTargets).write(to: alteredURL, options: .atomic)
            try rejects("tampered targets rejected") { try j.record(altered, reports: [target.originalID: .reportedSuccess]) }
            let shifted = ContinuumRefreshJournal.Attempt(schema: altered.schema, id: altered.id,
                                                          startedAt: altered.startedAt.addingTimeInterval(1),
                                                          targets: altered.targets, reports: nil)
            try JSONEncoder().encode(shifted).write(to: alteredURL, options: .atomic)
            try rejects("tampered startedAt rejected") { try j.record(altered, reports: [target.originalID: .reportedSuccess]) }
            try FileManager.default.removeItem(at: alteredURL)
            try FileManager.default.createSymbolicLink(at: alteredURL, withDestinationURL: linkTarget)
            try rejects("symlink record target rejected") { try j.record(altered, reports: [target.originalID: .reportedSuccess]) }
            let file = directory.appendingPathComponent("not-a-directory")
            try Data().write(to: file)
            let blocked = ContinuumRefreshJournal(directory: file)
            try rejects("cannot dispatch without persistence") { _ = try blocked.begin(targets: [target]) }
            try rejects("unavailable storage not empty") { _ = try blocked.scan() }
        default: throw Failure.assertion("unknown scenario")
        }
        print("PASS: \(mode)")
    }
}
