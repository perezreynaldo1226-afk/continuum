import Foundation

// Decides when an app is renewed, and which one. It renews nothing itself: that
// stays with SideStore and its fence, journal and policy, which hold the facts
// passed in here. Ask again after every app and whenever the app is opened or
// iOS grants time. There is no promise that iOS ever does.
struct RenewalSchedule {
    enum Choice { case automatic, paused, unreadable }
    enum Report { case success, failure, none }
    struct Attempt {
        let startedAt: Date
        // The end date when it started.
        let previousExpiry: Date
        let report: Report
        // Failed attempts in a row, this one included.
        var failures = 0
    }
    struct App {
        let id: String
        // The app that does the renewing. It is always kept alive.
        var isManager = false
        var choice = Choice.automatic
        // For the manager, from the profile of the running copy. For others it is
        // what SideStore recorded, which is not evidence from the device.
        let expiry: Date?
        var isRunning = false
        // A renewal must not ask for new App IDs. That is for the ledger.
        var needsAppIDs = false
        var last: Attempt?
    }
    enum Network { case ready, offline, signInPage, vpnConflict, cellular }
    // `unresolved`: something was sent to the device, and nobody knows what became of it.
    enum Fence { case free, busy, guestOpen, unresolved }
    enum Trigger: Equatable {
        case opened, background, shortcut
        // The user asked for these at this time.
        case user(Set<String>, at: Date)
    }
    struct Conditions {
        // The user agreed to automatic renewal once.
        var isAllowed = true
        var network = Network.ready
        // Turning mobile data off and on opens another app. Never without being asked.
        var allowsCellular = false
        var fence = Fence.free
        // An update, a restore or a new certificate is not finished.
        var isChanging = false
        var isPaired = true
        var isSignedIn = true
        // The longest recent time without a chance to renew.
        var longestGap: TimeInterval = 0
    }
    enum Wait: Equatable { case notDue, notAllowed, network(Network), busy, guestOpen, changing, retry }
    enum Problem: Equatable {
        case checkLastRenewal, pairAgain, signInAgain, closeApps, checkClock
        case unverified(String), unknownExpiry(String), unreadableChoice(String), needsAppIDs(String)
    }
    enum Decision: Equatable { case renew(String), wait(Wait), ask(Problem) }
    struct Alert: Equatable {
        enum Kind: String { case notRenewedYet, lastDay, lastHours, expired }
        let app: String
        let kind: Kind
        let at: Date
    }
    struct Answer: Equatable {
        let decision: Decision
        // What needs the user, also if another app can be renewed meanwhile.
        let problems: [Problem]
        // When to ask iOS for time. It may come later, or never.
        let lookAgain: Date?
    }

    static let hour: TimeInterval = 3_600
    let apps: [App]
    let conditions: Conditions

    // The manager starts three days early. Others start two days early, and up to
    // three if chances have been rare.
    func dueAt(_ app: App) -> Date? {
        guard let expiry = app.expiry else { return nil }
        let margin = app.isManager ? 72 * Self.hour : 48 * Self.hour + min(max(conditions.longestGap, 0), 24 * Self.hour)
        let due = expiry.addingTimeInterval(-margin)
        // A profile that ends soon anyway must not be renewed again and again.
        guard let last = app.last, last.report == .success, expiry > last.previousExpiry else { return due }
        return max(due, last.startedAt.addingTimeInterval(24 * Self.hour))
    }

    // Reported as done, and the end date is still the old one.
    private func isUnverified(_ app: App) -> Bool {
        guard let last = app.last, last.report == .success, let expiry = app.expiry else { return false }
        return expiry <= last.previousExpiry
    }

    // Only for attempts that certainly sent nothing, or whose result is settled.
    // Everything else holds the fence.
    private func retryAt(_ app: App, _ now: Date) -> Date? {
        guard let last = app.last, last.report != .success else { return nil }
        let isUrgent = app.expiry.map { $0.timeIntervalSince(now) < 24 * Self.hour } ?? false
        let wait = min(Self.hour / 4 * pow(2, Double(min(max(last.failures, 1), 10) - 1)), (isUrgent ? 1 : 6) * Self.hour)
        return last.startedAt.addingTimeInterval(wait)
    }

    func next(_ trigger: Trigger, at now: Date) -> Answer {
        var asked: Set<String> = [], askedAt = now, isUser = false
        if case .user(let ids, let time) = trigger { (asked, askedAt, isUser) = (ids, time, true) }

        var problems: [Problem] = [], ready: [App] = [], retries: [Date] = [], dues: [Date] = []
        for app in apps {
            if isUser {
                // Once for each time the user asks.
                guard asked.contains(app.id), app.last.map({ $0.startedAt < askedAt }) ?? true else { continue }
            }
            if !app.isManager, app.choice != .automatic {
                if app.choice == .unreadable { problems.append(.unreadableChoice(app.id)) }
                continue
            }
            if app.needsAppIDs { problems.append(.needsAppIDs(app.id)); continue }
            if isUser { ready.append(app); continue }
            guard let due = dueAt(app) else { problems.append(.unknownExpiry(app.id)); continue }
            if isUnverified(app) { problems.append(.unverified(app.id)); continue }
            if due > now { dues.append(due); continue }
            if let last = app.last, last.startedAt > now { problems.append(.checkClock); continue }
            if let retry = retryAt(app, now), retry > now { retries.append(retry); continue }
            // The manager may be open: it renews itself. Others may lose data.
            if app.isRunning && !app.isManager { retries.append(now.addingTimeInterval(Self.hour)); continue }
            ready.append(app)
        }
        // The manager first: without it nothing else can be renewed. Then what ends first.
        ready.sort { ($0.isManager ? 0 : 1, $0.expiry ?? .distantPast, $0.id) < ($1.isManager ? 0 : 1, $1.expiry ?? .distantPast, $1.id) }

        func answer(_ decision: Decision, _ time: Date? = nil) -> Answer {
            Answer(decision: decision, problems: problems, lookAgain: time ?? (retries + dues).min())
        }
        let soon = now.addingTimeInterval(Self.hour)
        // Holds for everything, also if the user asks.
        if conditions.fence == .unresolved { problems.insert(.checkLastRenewal, at: 0); return answer(.ask(.checkLastRenewal), soon) }
        guard let app = ready.first else {
            if let problem = problems.first { return answer(.ask(problem)) }
            return answer(.wait(retries.isEmpty ? .notDue : .retry))
        }
        if !isUser && !conditions.isAllowed { return Answer(decision: .wait(.notAllowed), problems: problems, lookAgain: nil) }
        if conditions.isChanging { return answer(.wait(.changing), soon) }
        switch conditions.fence {
        case .busy: return answer(.wait(.busy), soon)
        case .guestOpen:
            // Never closed for the user.
            let isUrgent = app.expiry.map { $0.timeIntervalSince(now) < 24 * Self.hour } ?? true
            return answer(isUser || isUrgent ? .ask(.closeApps) : .wait(.guestOpen), soon)
        case .free, .unresolved: break
        }
        if !conditions.isPaired { return answer(.ask(.pairAgain), soon) }
        if !conditions.isSignedIn { return answer(.ask(.signInAgain), soon) }
        switch conditions.network {
        case .ready: break
        // Another app cannot be opened from the background.
        case .cellular where conditions.allowsCellular && (isUser || trigger == .opened): break
        default: return answer(.wait(.network(conditions.network)), soon)
        }
        return answer(.renew(app.id), now)
    }

    // To be scheduled again after every change, in place of all earlier ones.
    // iOS shows them even if the app never gets time again.
    func alerts(at now: Date) -> [Alert] {
        apps.filter { $0.isManager || $0.choice != .paused }.flatMap { app -> [Alert] in
            guard let expiry = app.expiry else { return [] }
            return [(Alert.Kind.notRenewedYet, 36), (.lastDay, 24), (.lastHours, 6), (.expired, 0)]
                .map { Alert(app: app.id, kind: $0.0, at: expiry.addingTimeInterval(-Double($0.1) * Self.hour)) }
                .filter { $0.at > now }
        }
    }

    // The only thing the dashboard may call renewed: the end date moved.
    static func isRenewed(_ attempt: Attempt, expiry: Date?) -> Bool { expiry.map { $0 > attempt.previousExpiry } ?? false }
}
