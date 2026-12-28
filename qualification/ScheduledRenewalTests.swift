import Foundation

private let hour: TimeInterval = 3_600
private let start = Date(timeIntervalSince1970: 1_800_000_000)
private var root = URL(fileURLWithPath: "/nonexistent")
private var passed = 0

private func check(_ condition: Bool, _ message: String, line: UInt = #line) {
    guard condition else { fatalError("line \(line): \(message)") }
    passed += 1
}
private func at(_ hours: Double) -> Date { start.addingTimeInterval(hours * hour) }

// MARK: A simulated store

private struct Refused: Error {}
private struct Lost: Error {}

// What is on the device is separate from what the store recorded about it.
private final class Store: ContinuumRenewalStore {
    struct Copy { var recorded: Date; var device: Date; var paused = false; var unreadable = false }
    enum Behavior { case works, fails(Error), reportsOnly, changesButFails, unresolved, neverStarts }

    var time = start
    var copies: [String: Copy] = [:]
    var attempts: [ContinuumRefreshJournal.Attempt] = []
    var conditions = RenewalSchedule.Conditions()
    var behavior: [String: Behavior] = [:]
    var isReadable = true
    var isAllowed = true
    var isWithdrawn = false
    var renewed: [String] = [], readings = 0
    var previous: ContinuumRenewalReport?
    var duringRenewal: (() -> Void)?
    var beforeSecondLook: (() -> Void)?

    init(_ apps: [String: Double]) { for (id, left) in apps { copies[id] = Copy(recorded: at(left), device: at(left)) } }

    func isWanted(_ request: ContinuumRenewalRequest) -> Bool {
        let wanted = !isWithdrawn && (request.trigger == .user || isAllowed)
        beforeSecondLook?()
        return wanted
    }
    func facts() async throws -> ContinuumRenewalFacts {
        ContinuumRenewalFacts(apps: copies.map { id, copy in
            ContinuumRenewalFacts.App(id: id, name: "Name of " + id, isManager: id == "manager",
                                      choice: copy.unreadable ? .unreadable : copy.paused ? .paused : .automatic, recordedExpiry: copy.recorded)
        }, attempts: attempts.sorted { $0.startedAt > $1.startedAt }, conditions: conditions)
    }
    func renew(_ id: String) async throws {
        renewed.append(id)
        check(renewed.count < 100, "it never ends")
        if case .neverStarts? = behavior[id] { throw Refused() }
        time.addTimeInterval(60)
        let target = ContinuumRefreshJournal.Target(originalID: id, installedID: id + ".TEAM", previousExpiry: copies[id]!.recorded)
        var report: ContinuumRefreshJournal.Outcome? = .reportedSuccess
        let new = time.addingTimeInterval(168 * hour)
        var problem: Error?
        switch behavior[id] ?? .works {
        case .neverStarts: break
        case .works: copies[id]!.recorded = new; copies[id]!.device = new
        case .reportsOnly: copies[id]!.recorded = new
        case .changesButFails: copies[id]!.device = new; report = .reportedFailure; problem = Refused()
        case .fails(let error): report = .reportedFailure; problem = error
        case .unresolved: report = nil; problem = Lost(); conditions.fence = .unresolved
        }
        attempts.append(ContinuumRefreshJournal.Attempt(schema: 1, id: UUID(), startedAt: time, targets: [target], reports: report.map { [id: $0] }))
        time.addTimeInterval(60)
        duringRenewal?()
        if let problem { throw problem }
    }
    func installedExpiries() async -> [String: Date]? {
        readings += 1
        return isReadable ? copies.mapValues(\.device) : nil
    }
    func notice(for error: Error) -> ContinuumRenewalReport.Notice {
        switch error {
        case let error as ContinuumPortalGuard.NeedsUser: return error.change == .certificate ? .newCertificate : .needsAppIDs
        case is Lost: return .checkLastRenewal
        default: return .failed
        }
    }

    @discardableResult
    func run(_ trigger: ContinuumRenewalRequest.Trigger = .background, apps: [String] = [], gap: Double = 0) async -> ContinuumRenewalReport {
        let request = ContinuumRenewalRequest(id: UUID(), trigger: trigger, requestedAt: time, apps: apps, longestGap: gap * hour)
        let report = try! await ContinuumRenewalRun(request, previous: previous, store: self, now: { self.time }).perform()
        // Everything that is remembered goes through the file.
        try! report.write(root: root)
        previous = ContinuumRenewalReport.read(root: root, now: time)
        check(previous != nil && previous!.id == request.id && previous!.apps.count == report.apps.count, "the report can be read again")
        return report
    }
}

private func notices(_ report: ContinuumRenewalReport) -> [ContinuumRenewalReport.Notice] { report.items.map(\.notice) }

private func storeTests() async {
    // Due and not due. The manager comes first, and has 72 hours; others 48.
    var store = Store(["manager": 73, "a": 49, "b": 100])
    var report = await store.run()
    check(store.renewed.isEmpty && report.items.isEmpty && report.renewed.isEmpty, "nothing is due")
    check(report.nextLook == at(1), "it looks again when the first is due")
    check(report.apps.map(\.id) == ["manager", "a", "b"] && report.apps[0].isManager, "the manager is listed first")
    store = Store(["manager": 71, "a": 20, "b": 47, "c": 60])
    report = await store.run()
    check(store.renewed == ["manager", "a", "b"], "the manager first, then what ends first")
    check(report.renewed == ["a", "b", "manager"] && report.items.isEmpty, "all three are renewed")
    check(report.apps.filter { $0.readAt != nil }.count == 4, "every date was read from the device")
    await store.run()
    check(store.renewed.count == 3, "a second run does nothing")
    store = Store(["manager": 120, "a": 60])
    await store.run(gap: 30)
    check(store.renewed == ["a"], "rare chances start others earlier")
    store = Store(["manager": 160, "a": 160])
    await store.run(.user, apps: ["a"])
    check(store.renewed == ["a"], "the user can renew an app that is not due")

    // Choices. A choice that changes takes effect with the next app.
    store = Store(["manager": 160, "a": 20, "b": 20])
    store.copies["a"]!.paused = true
    store.copies["b"]!.unreadable = true
    report = await store.run()
    check(store.renewed.isEmpty && notices(report) == [.unreadableChoice] && report.items[0].app == "b", "paused and unreadable apps are left alone")
    check(report.apps.filter(\.isAutomatic).map(\.id) == ["manager"], "only the manager is automatic")
    check(!report.alerts.contains { $0.app == "a" } && report.alerts.contains { $0.app == "b" }, "no alerts for an app that the user paused")
    store = Store(["manager": 20, "a": 20])
    store.duringRenewal = { store.copies["a"]!.paused = true }
    await store.run()
    check(store.renewed == ["manager"], "an app paused meanwhile is not renewed")

    // Without consent, or after it was taken back, nothing starts by itself.
    store = Store(["manager": 20, "a": 20])
    store.duringRenewal = { store.isAllowed = false }
    report = await store.run()
    check(store.renewed == ["manager"] && report.nextLook == nil, "taking consent back stops the next app")
    let none = Store(["manager": 1])
    none.isAllowed = false
    let request = ContinuumRenewalRequest(id: UUID(), trigger: .background, requestedAt: start)
    do { _ = try await ContinuumRenewalRun(request, previous: nil, store: none, now: { start }).perform(); fatalError("ran without consent") } catch {
        check(error is ContinuumRenewalRun.Refusal && none.renewed.isEmpty, "refused without consent")
    }
    await none.run(.user, apps: ["manager"])
    check(none.renewed == ["manager"], "the user may still renew by hand")

    // Withdrawn: before the first app, right before sending, and between apps.
    for time in [start.addingTimeInterval(-ContinuumRenewalRequest.lifetime), start.addingTimeInterval(61)] {
        let old = ContinuumRenewalRequest(id: UUID(), trigger: .background, requestedAt: time)
        let store = Store(["manager": 1])
        check((try? await ContinuumRenewalRun(old, previous: nil, store: store, now: { start }).perform()) == nil && store.renewed.isEmpty, "an old request starts nothing")
    }
    store = Store(["manager": 1])
    var looks = 0
    store.beforeSecondLook = { looks += 1; if looks == 2 { store.isWithdrawn = true } }
    report = await store.run()
    check(store.renewed.isEmpty && report.renewed.isEmpty, "withdrawn right before sending")
    store = Store(["manager": 20, "a": 20])
    store.duringRenewal = { store.isWithdrawn = true }
    report = await store.run()
    check(store.renewed == ["manager"] && report.renewed == ["manager"], "what was sent is still finished and checked")

    // The fence: an unknown result stops everything, also what the user asks for.
    store = Store(["manager": 20, "a": 20])
    store.behavior["manager"] = .unresolved
    report = await store.run()
    check(store.renewed == ["manager"] && notices(report) == [.checkLastRenewal] && report.renewed.isEmpty, "nothing after an unknown result")
    check(store.readings == 0, "the device is not asked while something may still be running")
    await store.run(.user, apps: ["a"])
    await store.run()
    check(store.renewed == ["manager"], "never repeated while it is unresolved")
    store.conditions.fence = .free
    store.behavior = [:]
    store.time.addTimeInterval(hour)
    report = await store.run()
    check(store.renewed == ["manager", "manager", "a"] && report.renewed == ["a", "manager"], "goes on once it is settled")
    for (fence, notice) in [(RenewalSchedule.Fence.busy, ContinuumRenewalReport.Notice.busy), (.guestOpen, .closeApps)] {
        store = Store(["manager": 20])
        store.conditions.fence = fence
        report = await store.run()
        check(store.renewed.isEmpty && notices(report) == [notice], "waits for \(fence)")
    }

    // Networks. None of them starts anything, and each says what to do.
    let networks: [(RenewalSchedule.Network, ContinuumRenewalReport.Notice)] = [
        (.offline, .offline), (.signInPage, .networkSignIn), (.vpnConflict, .deviceConnection), (.cellular, .cellular)]
    for (network, notice) in networks {
        store = Store(["manager": 20])
        store.conditions.network = network
        report = await store.run(.opened)
        check(store.renewed.isEmpty && notices(report) == [notice] && report.nextLook == at(1), "waits on \(network)")
        store.conditions.network = .ready
        report = await store.run()
        check(report.renewed == ["manager"] && report.items.isEmpty, "renews once \(network) is over")
    }
    store = Store(["manager": 20])
    store.conditions.isPaired = false
    check(notices(await store.run()) == [.pairAgain] && store.renewed.isEmpty, "pair again")
    store.conditions.isPaired = true
    store.conditions.isSignedIn = false
    check(notices(await store.run()) == [.signInAgain] && store.renewed.isEmpty, "sign in again")

    // Reported as done is not renewed: only the date on the device counts.
    store = Store(["manager": 160, "a": 20])
    store.behavior["a"] = .reportsOnly
    report = await store.run()
    check(report.renewed.isEmpty && notices(report) == [.unverified] && report.apps.first { $0.id == "a" }!.expiry == at(20), "the old date stays")
    await store.run()
    check(store.renewed == ["a"], "not repeated by itself")
    store.behavior = [:]
    report = await store.run(.user, apps: ["a"])
    check(store.renewed == ["a", "a"] && report.renewed == ["a"] && report.items.isEmpty, "the user can repeat it")
    store = Store(["manager": 160, "a": 20])
    store.isReadable = false
    report = await store.run()
    check(report.renewed.isEmpty && notices(report) == [.deviceConnection] && report.nextLook == store.time.addingTimeInterval(hour), "could not be checked")
    store.isReadable = true
    store.time.addTimeInterval(hour)
    report = await store.run()
    check(store.renewed == ["a"] && report.items.isEmpty && report.apps.first { $0.id == "a" }!.expiry! > at(160), "checked later, not renewed again")
    store = Store(["manager": 160, "a": 20])
    store.behavior["a"] = .changesButFails
    report = await store.run()
    check(report.renewed == ["a"] && report.items.isEmpty, "an error after the change is not a failure")
    // Renewed by hand in the signing manager: read once before deciding.
    store = Store(["manager": 160, "a": 20])
    try! await store.renew("a")
    store.renewed = []
    report = await store.run()
    check(store.renewed.isEmpty && store.readings == 1 && report.apps.first { $0.id == "a" }!.readAt != nil, "a renewal by hand is checked, not repeated")
    // A date read earlier says nothing about a later renewal.
    let old = store.copies["a"]!.device
    store.time = old.addingTimeInterval(-20 * hour)
    // Installed again meanwhile, which is not a renewal: seen because the record moved.
    store.copies["manager"] = .init(recorded: at(900), device: at(900))
    store.copies["a"]!.paused = true
    report = await store.run()
    check(store.renewed.isEmpty && report.apps.first { $0.isManager }!.expiry == at(900), "a new installation is noticed")
    store.copies["a"]!.paused = false
    store.isReadable = false
    try! await store.renew("a")
    store.renewed = []
    report = await store.run()
    check(store.renewed.isEmpty && report.apps.first { $0.id == "a" }!.expiry == old && notices(report) == [.deviceConnection], "an old reading is not used")

    // Failures: others go on, and this one is tried again later, more rarely.
    store = Store(["manager": 20, "a": 20])
    store.behavior["manager"] = .fails(Refused())
    report = await store.run()
    check(store.renewed == ["manager", "a"] && report.items == [.init(notice: .failed, app: "manager")] && report.renewed == ["a"], "the next app is not held up")
    let first = report.nextLook!
    report = await store.run()
    check(store.renewed.count == 2 && report.items == [.init(notice: .failed, app: "manager")], "not again at once, and still shown")
    store.time = first
    report = await store.run()
    check(store.renewed == ["manager", "a", "manager"], "again after a while")
    check(report.nextLook!.timeIntervalSince(store.time) > 1.5 * first.timeIntervalSince(start), "and then after a longer while")
    // Refused before there is a record of it.
    store = Store(["manager": 20, "a": 20])
    store.behavior["manager"] = .neverStarts
    report = await store.run()
    check(store.renewed == ["manager", "a"] && report.nextLook == store.time.addingTimeInterval(hour), "once in a run")

    // What needs the user is not tried again until the user has tried.
    for (change, notice) in [(ContinuumPortalGuard.Change.appID, ContinuumRenewalReport.Notice.needsAppIDs), (.certificate, .newCertificate)] {
        store = Store(["manager": 160, "a": 20])
        store.behavior["a"] = .fails(ContinuumPortalGuard.NeedsUser(change: change))
        report = await store.run()
        check(report.items == [.init(notice: notice, app: "a")], "asks the user")
        store.time.addTimeInterval(12 * hour)
        report = await store.run()
        check(store.renewed == ["a"] && report.items == [.init(notice: notice, app: "a")], "held, also after a restart")
        store.behavior = [:]
        try! await store.renew("a")
        report = await store.run()
        check(store.renewed == ["a", "a"] && report.items.isEmpty && report.apps.allSatisfy { $0.held == nil }, "released by the user's own renewal")
    }

    // All parts of an app.
    let profiles = [("app", at(10)), ("app", at(90)), ("app.one", at(50)), ("other", at(1))].map { (bundleID: $0.0, expiry: $0.1) }
    check(ContinuumRenewalRun.expiry(of: "app", extensions: [], in: profiles) == at(90), "the profile that ends last")
    check(ContinuumRenewalRun.expiry(of: "app", extensions: ["app.one", "app.two"], in: profiles) == at(50), "the part that ends first")
    check(ContinuumRenewalRun.expiry(of: "app.two", extensions: ["app.one"], in: profiles) == nil, "no profile, no date")

    // Alerts, for many apps: the manager's are never crowded out.
    store = Store(Dictionary(uniqueKeysWithValues: (0..<100).map { ("app\($0)", 100.0) } + [("manager", 160)]))
    report = await store.run()
    check(report.apps.count == 64 && report.apps[0].id == "manager" && report.alerts.count == 24, "limited lists")
    check(report.alerts.prefix(4).map(\.kind) == [.notRenewedYet, .lastDay, .lastHours, .expired] && report.alerts.prefix(4).allSatisfy { $0.app == "manager" }, "all of the manager's")
    check(report.alerts[3].at == at(160), "at the end date")

    // Sixty days of a phone that gives time every day.
    store = Store(["manager": 168, "a": 168, "b": 150])
    var lowest = 1_000.0
    for _ in 0..<60 {
        store.time.addTimeInterval(24 * hour)
        await store.run()
        lowest = min(lowest, store.copies.values.map { $0.device.timeIntervalSince(store.time) / hour }.min()!)
    }
    check(lowest >= 24, "nothing came close to ending: \(lowest) h")
    check(store.renewed.count < 60, "and not more often than needed: \(store.renewed.count)")
}

private func guardTests() async {
    let portal = ContinuumPortalGuard()
    func refused() -> Bool { do { try portal.check(.certificate); return false } catch { return error as? ContinuumPortalGuard.NeedsUser == .init(change: .certificate) } }
    check(!refused(), "nothing is refused when the user is there")
    await portal.unattended {
        check(refused(), "refused while nobody is there")
        await portal.unattended {}
        check(refused(), "still refused after an inner run")
        let other = await Task.detached { refused() }.value
        check(other, "on every thread")
    }
    check(!refused(), "over with the run")
    try? await portal.unattended { throw Refused() }
    check(!refused(), "also after an error")
}

private func fileTests() throws {
    let request = ContinuumRenewalRequest(id: UUID(), trigger: .user, requestedAt: start, apps: ["a"])
    try request.write(root: root)
    check(ContinuumRenewalRequest.read(root: root) == request, "a request can be read")
    ContinuumRenewalRequest.withdraw(UUID(), root: root)
    check(ContinuumRenewalRequest.read(root: root) == request, "only its own request is withdrawn")
    ContinuumRenewalRequest.withdraw(request.id, root: root)
    check(ContinuumRenewalRequest.read(root: root) == nil, "withdrawn")
    for bad in [ContinuumRenewalRequest(id: UUID(), trigger: .user, requestedAt: start), .init(id: UUID(), trigger: .opened, requestedAt: start, apps: ["a"]),
                .init(schema: 2, id: UUID(), trigger: .opened, requestedAt: start), .init(id: UUID(), trigger: .opened, requestedAt: start, longestGap: -1)] {
        try bad.write(root: root)
        check(ContinuumRenewalRequest.read(root: root) == nil, "refused: \(bad)")
    }
    check(!ContinuumRenewalConsent.isGiven(root: root), "no file, no consent")
    try ContinuumRenewalConsent(allowed: true, changedAt: start).write(root: root)
    check(ContinuumRenewalConsent.isGiven(root: root), "consent")
    try ContinuumRenewalConsent(allowed: false, changedAt: start).write(root: root)
    check(!ContinuumRenewalConsent.isGiven(root: root), "taken back")
    let file = root.appendingPathComponent(ContinuumRenewalConsent.filename)
    for bad in ["", "{}", #"{"schema":2,"allowed":true,"changedAt":0}"#] {
        try Data(bad.utf8).write(to: file)
        check(!ContinuumRenewalConsent.isGiven(root: root), "damaged consent means no")
    }
    let elsewhere = root.appendingPathComponent("elsewhere.json")
    try Data(#"{"schema":1,"allowed":true,"changedAt":0}"#.utf8).write(to: elsewhere)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
    check(!ContinuumRenewalConsent.isGiven(root: root), "a link is not followed")
    try FileManager.default.removeItem(at: file)
    var report = ContinuumRenewalReport(id: UUID(), finishedAt: start)
    try report.write(root: root)
    check(ContinuumRenewalReport.read(root: root, now: start) == report && ContinuumRenewalReport.read(root: root, now: at(-1)) == nil, "not from the future")
    report.apps = [.init(id: "a", name: "A"), .init(id: "a", name: "B")]
    try report.write(root: root)
    check(ContinuumRenewalReport.read(root: root, now: start) == nil, "one entry for each app")
}

// MARK: A simulated host

@MainActor
private final class Host: ContinuumRenewalHost {
    var isAvailable = true, isAllowed = true
    var chances: [Date] = []
    var time = start
    var wanted: Date?
    var asked: [ContinuumRenewalRequest] = [], withdrawn: [UUID] = []
    var stored: ContinuumRenewalReport?
    var scheduled: [ContinuumRenewalReport.Alert] = [], isScheduled = 0
    var notified: [ContinuumRenewalReport.Item] = []
    // What the store does with a request. Nil: it never answers.
    var answer: ((ContinuumRenewalRequest) -> ContinuumRenewalReport?)?
    var error: Error?
    // Holds a request until it is let go.
    var isHeld = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func requestTime(at date: Date) { wanted = date }
    func cancelTime() { wanted = nil }
    func ask(_ request: ContinuumRenewalRequest) async throws {
        asked.append(request)
        check(wanted == nil || !isAllowed || wanted! >= time.addingTimeInterval(hour), "time was requested before the store was asked")
        if isAllowed { check(wanted != nil, "there is another chance if this process ends now") }
        if isHeld { await withCheckedContinuation { waiting.append($0) } }
        if let error { throw error }
        if let report = answer?(request) { stored = report }
    }
    func letGo() { isHeld = false; waiting.forEach { $0.resume() }; waiting = [] }
    func withdraw(_ id: UUID) { withdrawn.append(id) }
    func report() -> ContinuumRenewalReport? { stored }
    func schedule(_ alerts: [ContinuumRenewalReport.Alert], from report: ContinuumRenewalReport) { scheduled = alerts; isScheduled += 1 }
    func notify(_ items: [ContinuumRenewalReport.Item], from report: ContinuumRenewalReport) { notified += items }
    func cancelAlerts() { scheduled = [] }

    func reply(next: Double?, _ items: [ContinuumRenewalReport.Item] = []) {
        answer = { [unowned self] request in
            var report = ContinuumRenewalReport(id: request.id, finishedAt: time, items: items, nextLook: next.map { self.time.addingTimeInterval($0 * hour) })
            report.alerts = [.init(app: "manager", kind: .expired, at: time.addingTimeInterval(100 * hour))]
            return report
        }
    }
}

@MainActor
private final class BackgroundTask: ContinuumRenewalTask {
    var onExpiration: (() -> Void)?
    var results: [Bool] = []
    func complete(success: Bool) { results.append(success) }
}

@MainActor private func settle() async { for _ in 0..<50 { await Task.yield() } }

@MainActor
private func hostTests() async {
    func make() -> (Host, ContinuumRenewalWake) {
        let host = Host()
        host.reply(next: 40)
        return (host, ContinuumRenewalWake(host: host, now: { host.time }))
    }

    // Switched off, and without consent.
    var (host, wake) = make()
    host.isAvailable = false
    for trigger in [ContinuumRenewalRequest.Trigger.opened, .background, .shortcut, .user] {
        let outcome = await wake.wake(trigger, apps: trigger == .user ? ["a"] : [])
        check(outcome == .off, "off")
    }
    wake.consentChanged()
    check(host.asked.isEmpty && host.wanted == nil && host.chances.isEmpty, "a build without it does nothing at all")
    (host, wake) = make()
    host.isAllowed = false
    host.wanted = start
    let refused = await wake.wake(.background)
    check(refused == .off && host.asked.isEmpty && host.wanted == nil, "no consent, no work, and nothing left with iOS")
    let byHand = await wake.wake(.user, apps: ["a"])
    check(byHand == .answered && host.asked.map(\.apps) == [["a"]] && host.wanted == nil && host.isScheduled == 0, "by hand without consent")
    let empty = await wake.wake(.user)
    check(empty == .off && host.asked.count == 1, "nothing was asked for")

    // Asks only when it is time, and iOS at least once a day.
    (host, wake) = make()
    var outcome = await wake.wake(.opened)
    check(outcome == .answered && host.asked.count == 1 && host.wanted == at(24) && host.isScheduled == 1, "the first time")
    host.time = at(24)
    outcome = await wake.wake(.background)
    check(outcome == .notDue && host.asked.count == 1 && host.wanted == at(40), "not due")
    host.time = at(40)
    outcome = await wake.wake(.background)
    check(outcome == .answered && host.asked.count == 2 && host.asked[1].longestGap == 24 * hour, "due, and the longest gap is passed on")
    host.time = at(39)
    outcome = await wake.wake(.opened)
    check(outcome == .answered, "a report from the future is not trusted")
    host.reply(next: nil)
    host.stored = nil
    _ = await wake.wake(.opened)
    host.time = at(62)
    outcome = await wake.wake(.opened)
    check(outcome == .notDue, "no date: once a day")
    host.time = at(63)
    outcome = await wake.wake(.opened)
    check(outcome == .answered, "no date: after a day")
    host.reply(next: 0.01)
    _ = await wake.wake(.user, apps: ["a"])
    check(host.wanted == host.time.addingTimeInterval(hour / 4), "never sooner than in 15 minutes")

    // Several triggers at once.
    (host, wake) = make()
    host.isHeld = true
    let opened = Task { await wake.wake(.opened) }
    await settle()
    let background = Task { await wake.wake(.background) }
    let shortcut = Task { await wake.wake(.shortcut) }
    let user = Task { await wake.wake(.user, apps: ["a"]) }
    await settle()
    check(host.asked.count == 1 && wake.isRunning, "one run for all")
    host.letGo()
    let outcomes = await [opened.value, background.value, shortcut.value, user.value]
    check(outcomes == [.answered, .answered, .answered, .answered] && host.asked.map(\.trigger) == [.opened, .user], "the user's request comes after it")
    check(!wake.isRunning, "all done")

    // No answer, an error, and an answer to something else.
    for kind in 0..<3 {
        (host, wake) = make()
        if kind == 0 { host.answer = nil }
        if kind == 1 { host.error = Refused() }
        if kind == 2 { host.answer = { _ in ContinuumRenewalReport(id: UUID(), finishedAt: start) } }
        host.scheduled = [.init(app: "manager", kind: .expired, at: at(9))]
        outcome = await wake.wake(.background)
        guard case .unanswered = outcome else { fatalError("claims an answer: \(kind)") }
        check(host.withdrawn == host.asked.map(\.id) && host.wanted == at(1) && host.isScheduled == 0 && host.scheduled.count == 1, "tried later, and the alerts stay")
    }

    // Background tasks end exactly once.
    (host, wake) = make()
    var task = BackgroundTask()
    await wake.handle(task)
    check(task.results == [true], "done")
    task.onExpiration?()
    check(task.results == [true], "only once")
    (host, wake) = make()
    host.answer = nil
    task = BackgroundTask()
    await wake.handle(task)
    check(task.results == [false], "no answer is not a success")
    (host, wake) = make()
    host.isHeld = true
    task = BackgroundTask()
    let expiring = Task { await wake.handle(task) }
    await settle()
    task.onExpiration?()
    check(task.results == [false] && host.withdrawn == host.asked.map(\.id) && host.wanted == at(1), "taken back: nothing more is started")
    check(wake.isRunning, "but what was sent is not cut off")
    host.letGo()
    await expiring.value
    check(task.results == [false] && host.stored != nil, "it ends without a second result")
    // Taken back while it waits for something that was started in the app.
    (host, wake) = make()
    host.isHeld = true
    let inApp = Task { await wake.wake(.opened) }
    await settle()
    task = BackgroundTask()
    let joining = Task { await wake.handle(task) }
    await settle()
    task.onExpiration?()
    check(task.results == [false] && host.withdrawn.isEmpty, "a run in the app goes on")
    host.letGo()
    _ = await inApp.value
    await joining.value

    // Notifications: only for what the user has to do, in the background, and once.
    (host, wake) = make()
    let pair = ContinuumRenewalReport.Item(notice: .pairAgain), offline = ContinuumRenewalReport.Item(notice: .offline)
    host.reply(next: 1, [pair, offline])
    _ = await wake.wake(.background)
    check(host.notified == [pair], "what needs the user")
    host.time = at(1)
    _ = await wake.wake(.background)
    check(host.asked.count == 2 && host.notified == [pair], "not again")
    host.time = at(2)
    host.reply(next: 1, [pair, .init(notice: .needsAppIDs, app: "a")])
    _ = await wake.wake(.background)
    check(host.notified == [pair, .init(notice: .needsAppIDs, app: "a")], "but something new")
    host.reply(next: 1)
    host.time = at(3)
    _ = await wake.wake(.background)
    host.time = at(4)
    host.reply(next: 1, [pair])
    _ = await wake.wake(.opened)
    check(host.notified.count == 2, "not while the app is open")

    // After a restart only the files and what iOS holds are left.
    let again = ContinuumRenewalWake(host: host, now: { host.time })
    outcome = await again.wake(.opened)
    check(outcome == .notDue && host.asked.count == 5, "a restart repeats nothing")

    // Consent.
    host.time = at(5)
    host.isAllowed = false
    again.consentChanged()
    check(host.wanted == nil && host.scheduled.isEmpty, "taking it back removes everything")
    host.isAllowed = true
    again.consentChanged()
    check(host.wanted == at(6), "giving it asks iOS for time")
    host.chances = (0..<100).map { at(Double($0) / 100) } + [at(-24 * 15), at(50)]
    _ = await again.wake(.opened)
    check(host.chances.count == 32 && host.chances.last == at(5) && host.chances.allSatisfy { $0 <= at(5) }, "a short list of chances")

    for notice in ContinuumRenewalReport.Notice.allCases {
        for name in [nil, "Some App"] {
            let text = notice.text(app: name)
            check(!text.title.isEmpty && text.detail.hasSuffix("."), "every notice says what to do")
        }
        // What needs the user has a button, or is done outside of this app.
        check(notice.step != .none || !notice.needsUser || [.checkClock, .deviceConnection].contains(notice), "no way on: \(notice)")
    }
    let manager = ContinuumRenewalReport.App(id: "m", name: "LiveContainer", isManager: true)
    check(ContinuumRenewalReport.Alert(app: "m", kind: .expired, at: start).text(app: manager).detail.contains("Don't delete it"), "deleting it would lose data")
}

@main
private enum Tests {
    static func main() async throws {
        root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try fileTests()
        await guardTests()
        await storeTests()
        await hostTests()
        print("PASS: scheduled renewal, \(passed) checks")
    }
}
