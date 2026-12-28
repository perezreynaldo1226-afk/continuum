import Foundation

@main
struct InterfaceTests {
    enum Failure: Error { case assertion(String) }
    static func require(_ condition: Bool, _ name: String) throws {
        guard condition else { throw Failure.assertion(name) }
        print("PASS: " + name)
    }

    static func tabs() throws {
        func arrange(_ present: [String], saved: [String]) -> [String] {
            let standard = LCTabOrdering.standard(addOns: present)
            return LCTabOrdering.arrange(standard.filter(present.contains), saved: saved)
        }
        let five = ["settings", "tweaks", "renewal", "repos", "apps"]
        try require(arrange(five, saved: []) == LCTabOrdering.builtIn, "five tabs in standard order")
        try require(arrange(["sources", "apps", "renewal", "tweaks", "settings"], saved: [])
                    == ["apps", "sources", "renewal", "tweaks", "settings"], "Sources stands where Repos will be")
        try require(arrange(five + ["sources"], saved: []) == ["apps", "repos", "sources", "renewal", "tweaks", "settings"], "AddOn tab follows Repos")
        let custom = ["settings", "renewal", "tweaks", "repos", "apps"]
        try require(arrange(five, saved: custom) == custom, "saved order kept")
        try require(arrange(five, saved: ["tweaks", "apps", "renewal", "settings"])
                    == ["tweaks", "apps", "repos", "renewal", "settings"], "new tab joins a saved order after Apps, not after Settings")
        try require(arrange(five, saved: ["settings"]) == ["apps", "repos", "renewal", "tweaks", "settings"], "tabs without a saved neighbour come first")
        try require(arrange(["apps", "settings"], saved: ["gone", "settings", "settings", "apps"]) == ["settings", "apps"], "absent and repeated tags ignored")
        for saved in [[], custom, ["sources"], ["renewal", "renewal"]] {
            let result = arrange(five + ["sources"], saved: saved)
            try require(Set(result) == Set(five + ["sources"]) && result.count == 6, "every tab appears once \(saved)")
        }
    }

    static func renewal() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func text(_ left: TimeInterval?) -> String { LCExpiryState.describe(expiry: left.map(now.addingTimeInterval), now: now) }
        func state(_ left: TimeInterval?) -> LCExpiryState { LCExpiryState(expiry: left.map(now.addingTimeInterval), now: now) }
        for (left, expectedState, expectedText) in [
            (nil, .unknown, "No expiry reported"),
            (-5, .expired, "Reported expired"),
            (0, .expired, "Reported expired"),
            (1, .soon, "Expires in less than an hour"),
            (3_600, .soon, "Expires in 1 hour"),
            (7_200, .soon, "Expires in 2 hours"),
            (172_799, .soon, "Expires in 47 hours"),
            (172_800, .soon, "Expires in 2 days"),
            (172_801, .later, "Expires in 2 days"),
            (604_799, .later, "Expires in 6 days"),
            (1e30, .later, "Expires in 100000 days")
        ] as [(TimeInterval?, LCExpiryState, String)] {
            try require(state(left) == expectedState && text(left) == expectedText, "expiry \(left.map { String($0) } ?? "missing")")
        }
        func app(_ id: String, _ left: TimeInterval?, active: Bool = true) -> ContinuumDashboardSnapshot.App {
            .init(id: id, name: id, active: active, reportedExpiry: left.map(now.addingTimeInterval), renewal: .automatic)
        }
        let snapshot = ContinuumDashboardSnapshot.make(apps: [app("late", 900_000), app("soon", 5), app("gone", -5),
                                                              app("off", -5, active: false), app("undated", nil)], records: [], now: now)
        try require(snapshot.expiringApps(now: now).map(\.id) == ["gone", "soon"], "warning counts active expiring apps only")
        try require(!snapshot.isStale(now: now.addingTimeInterval(86_400)) && snapshot.isStale(now: now.addingTimeInterval(86_401)), "day-old list is stale")
        func summary(_ good: Int, _ bad: Int, _ none: Int) -> String {
            ContinuumDashboardSnapshot.HistoryEntry(id: UUID(), startedAt: now, succeeded: good, failed: bad, noResult: none).summary
        }
        try require(summary(2, 1, 3) == "2 reported renewed, 1 failed, 3 with no result", "mixed history entry")
        try require(summary(0, 0, 1) == "1 with no result", "interrupted entry claims nothing else")
    }

    static func main() throws {
        try tabs()
        try renewal()
    }
}
