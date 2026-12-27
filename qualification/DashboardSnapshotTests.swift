import Foundation

@main
struct DashboardSnapshotTests {
    enum Failure: Error { case assertion(String) }
    static func reject(_ name: String, _ block: () throws -> Void) throws {
        do { try block() } catch { print("PASS: " + name); return }
        throw Failure.assertion(name)
    }
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let path = root.appendingPathComponent(ContinuumDashboardSnapshot.filename)
        let now = Date(timeIntervalSince1970: 1000)
        func data(schema: Int = 1, date: Date = now, active: Int = 2, inactive: Int = 1,
                  paused: Int = 1, unreadable: Int = 0) throws -> Data {
            try JSONEncoder().encode(ContinuumDashboardSnapshot(schema: schema, generatedAt: date,
                activeNativeRecords: active, inactiveNativeRecords: inactive, pausedNativeRecords: paused,
                unreadablePreferences: unreadable, earliestReportedExpiry: now.addingTimeInterval(500)))
        }
        try data().write(to: path)
        let read = try ContinuumDashboardSnapshot.read(root: root, now: now)
        guard read.activeNativeRecords == 2, read.pausedNativeRecords == 1 else { throw Failure.assertion("valid summary") }
        print("PASS: valid advisory summary")
        for (label, bytes) in [
            ("wrong schema", try data(schema: 2)),
            ("future timestamp", try data(date: now.addingTimeInterval(61))),
            ("negative count", try data(active: -1)),
            ("inconsistent count", try data(paused: 4)),
            ("excess count", try data(active: 10001)),
            ("malformed", Data("not JSON".utf8)),
            ("oversized", Data(repeating: 0, count: 8193))
        ] {
            try bytes.write(to: path)
            try reject(label) { _ = try ContinuumDashboardSnapshot.read(root: root, now: now) }
        }
    }
}
