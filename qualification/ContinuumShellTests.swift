import Foundation

// Tests for the Library's reading of the engine (LiveContainer_Continuum_Shell.patch): the signature state on recorded
// facts, and EngineWorld's pins and launch rules over stand-in engine types.
@main
struct ContinuumShellTests {
    enum Failure: Error { case assertion(String) }
    static func require(_ condition: Bool, _ name: String) throws {
        guard condition else { throw Failure.assertion(name) }
        print("PASS: " + name)
    }

    static func profile(_ body: String) -> Data {
        Data(("\u{30}\u{82}binary CMS header<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>" + body
              + "</dict></plist>\u{a0}signature bytes").utf8)
    }

    @MainActor static func main() async throws {
        let day: TimeInterval = 86_400
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        // Every combination of the two facts: an old profile in this copy, a newer one, none; opened or not.
        for opened in [now - 3 * day, now - day, nil] as [Date?] {
            for builtIn in [now - 5 * day, now - 2 * day, now + 3 * day, nil] as [Date?] {
                try require(EngineSignature(opened: opened, builtIn: builtIn).readiness == .unknown,
                            "opened \(opened.map { "\(Int(($0.timeIntervalSince(now)) / day))d" } ?? "?"), profile \(builtIn.map { "\(Int(($0.timeIntervalSince(now)) / day))d" } ?? "none"): neither valid nor expired")
            }
        }

        try require(EngineSignature.expiry(in: profile("<key>ExpirationDate</key><date>2033-05-20T00:00:00Z</date>")) != nil, "the date is read")
        try require(EngineSignature.expiry(in: profile("<key>Name</key><string>x</string>")) == nil, "no date: none")
        try require(EngineSignature.expiry(in: profile("<key>ExpirationDate</key><string>tomorrow</string>")) == nil, "not a date: none")
        try require(EngineSignature.expiry(in: Data("no plist at all".utf8)) == nil, "no plist: none")
        try require(EngineSignature.expiry(in: Data("<?xml version=\"1.0\"?><plist><dict>".utf8)) == nil, "cut off: none")
        try require(EngineSignature.read(profile: nil, opened: now).builtIn == nil, "no profile: no date")
        let start = EngineSignature.processStart()
        try require(start.map { $0 <= Date() && Date().timeIntervalSince($0) < 3600 } ?? false, "this process's start is read")

        // EngineWorld over the stand-in engine.
        let model = SharedModel()
        let defaults = UserDefaults(suiteName: "continuum-shell-tests-\(getpid())")!
        let apps = (0..<6).map { LCAppModel("App \($0)", "com.example.\($0)") }
        model.apps = apps
        let world = EngineWorld(model: model, defaults: defaults,
                                signature: { EngineSignature(opened: now - day, builtIn: now - 3 * day) })   // Renewed: old profile, opened later.
        try await Task.sleep(nanoseconds: 50_000_000)
        try require(world.apps.map(\.id) == apps.map(\.gridIdentifier), "the engine's apps, in its order")
        try require(world.segments.map(\.readiness) == [.unknown], "the Thread doesn't claim a state")

        for a in world.apps.prefix(4) { world.togglePin(a, limit: 4) }
        world.togglePin(world.apps[4], limit: 4)
        try require(world.presentPins == world.apps.prefix(4).map(\.id), "four pins at most")
        model.apps = Array(apps.dropFirst(2))                  // Two pinned apps removed or hidden.
        try await Task.sleep(nanoseconds: 50_000_000)
        try require(world.presentPins == [apps[2].gridIdentifier, apps[3].gridIdentifier], "gone apps' pins aren't shown")
        world.togglePin(world.apps.first { $0.model === apps[4] }!, limit: 4)
        world.togglePin(world.apps.first { $0.model === apps[5] }!, limit: 4)
        try require(world.presentPins.count == 4, "gone apps' pins don't take a place")

        let removed = EngineApp(id: apps[0].gridIdentifier, model: apps[0])
        world.open(removed)
        try await Task.sleep(nanoseconds: 50_000_000)
        try require(apps[0].launches == 0, "an app no longer listed isn't opened")
        let present = world.apps[0]
        present.model.running = true
        world.open(present)
        try await Task.sleep(nanoseconds: 50_000_000)
        try require(present.model.launches == 0, "not while it runs")
        present.model.running = false
        present.model.appInfo.isLocked = true
        LCUtils.allow = false
        world.open(present)
        try await Task.sleep(nanoseconds: 50_000_000)
        try require(present.model.launches == 0, "locked: not without authentication")
        LCUtils.allow = true
        world.open(present)
        try await Task.sleep(nanoseconds: 50_000_000)
        try require(present.model.launches == 1, "locked and authenticated: opened once")
        present.model.appInfo.isLocked = false
        world.open(present)                                    // An old profile in this copy is no reason to refuse.
        try await Task.sleep(nanoseconds: 50_000_000)
        try require(present.model.launches == 2 && world.said == "launch error", "opened with an old profile in this copy; the engine's error is shown")

        // The engine's own list decides, not the copy the Library drew last: removed just now, before it was delivered.
        let last = world.apps.first { $0.model === apps[5] }!
        model.apps.removeAll { $0 === apps[5] }
        try require(!world.isListed(apps[5]) && world.apps.contains { $0.model === apps[5] },
                    "the engine's list counts before the Library's copy has caught up")
        world.open(last)
        try await Task.sleep(nanoseconds: 50_000_000)
        try require(apps[5].launches == 0, "removed from the engine's list just now: not opened")

        // Started while authentication was asked.
        let slow = world.apps.first { $0.model === apps[4] }!
        slow.model.appInfo.isLocked = true
        LCUtils.whileAsking = { slow.model.running = true }
        world.open(slow)
        try await Task.sleep(nanoseconds: 50_000_000)
        try require(slow.model.launches == 0, "started while authenticating: not opened again")
        LCUtils.whileAsking = {}
        defaults.removePersistentDomain(forName: "continuum-shell-tests-\(getpid())")
    }
}
