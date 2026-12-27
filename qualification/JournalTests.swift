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
            try Data("malformed".utf8).write(to: directory.appendingPathComponent("bad.json"))
            let corrupt = try j.scan()
            try require(corrupt.unfinished == 1 && corrupt.reportedUnverified == 3 && corrupt.unreadable == 1, "corruption visible")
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
