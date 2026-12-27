import Foundation

// Drives the shipped bridge coordinator, receipts and peer logic with a fake
// transport. No extension, XPC connection, or device is involved.
final class FakePeer: BridgeSession, @unchecked Sendable {
    enum Launch { case normal, never, throwsError, disconnects }
    enum Behavior {
        case succeed, fail, silent, beating(Int), crash(BridgeReceipts.Phase?), duplicate, foreign, ignoreRequest
    }
    let coordinator: BridgeCoordinator
    let launch: Launch
    var behaviors: [Behavior]
    let process = BridgePeer()
    private let lock = NSLock()
    private var connected = false
    private(set) var requests: [BridgeRequest] = []
    private(set) var terminated = 0

    init(_ coordinator: BridgeCoordinator, launch: Launch = .normal, _ behaviors: [Behavior] = [.succeed]) {
        self.coordinator = coordinator
        self.launch = launch
        self.behaviors = behaviors
    }

    var isConnected: Bool { lock.withLock { connected } }
    var sent: Int { lock.withLock { requests.count } }

    func start() throws {
        switch launch {
        case .normal:
            lock.withLock { connected = true }
            coordinator.peerLaunched(self)      // before the waiter registers
        case .never: break
        case .throwsError: throw bridgeError("extension missing")
        case .disconnects: disconnect()
        }
    }

    func disconnect() {
        lock.withLock { connected = false }
        coordinator.peerDisconnected(self, bridgeError("connection lost"))
    }

    // Releasing the lock stands in for the kernel closing it at process exit.
    func exit() { process.hostDisconnected() }

    // A killed process reports nothing more.
    func terminate() { lock.withLock { terminated += 1 }; exit() }
    private func report(_ request: String, _ error: String?) {
        if terminated == 0 { coordinator.peerFinished(request, error: error) }
    }
    func close() { lock.withLock { connected = false } }

    func send(_ request: BridgeRequest, mangledName: String) throws {
        let decoded = try BridgeRequest.decode(request.encoded())
        let behavior: Behavior = lock.withLock {
            requests.append(decoded)
            return behaviors.isEmpty ? .succeed : behaviors.removeFirst()
        }
        Task { await self.run(decoded, behavior) }
    }

    func run(_ request: BridgeRequest, _ behavior: Behavior) async {
        if case .ignoreRequest = behavior { return }
        let receipts = BridgeReceipts(directory: URL(fileURLWithPath: request.receipts, isDirectory: true))
        do { try await process.begin(request.id, receipts: receipts) }
        catch { report(request.id, error.localizedDescription); return }
        func end(_ error: String?) {
            process.end(request.id, receipts: receipts, succeeded: error == nil)
            report(request.id, error)
        }
        switch behavior {
        case .succeed: end(nil)
        case .fail: end("no VPN")
        case .silent, .ignoreRequest: break
        case .beating(let count):
            for step in 1...count {
                try? await Task.sleep(nanoseconds: 100_000_000)
                coordinator.peerProgress(Double(step) / Double(count), request: request.id)
            }
            end(nil)
        case .crash(let phase):
            if let phase, phase != .accepted { try? receipts.finish(request.id, succeeded: phase == .succeeded) }
            process.end(phase == nil ? UUID().uuidString : request.id, receipts: BridgeReceipts(directory: URL(fileURLWithPath: "/nonexistent")), succeeded: false)
            exit()
            disconnect()
        case .duplicate: end("first"); coordinator.peerFinished(request.id, error: nil)
        case .foreign:
            coordinator.peerFinished(UUID().uuidString, error: "another request")
            end(nil)
        }
    }

    func finishLate(_ error: String?) {
        guard let request = lock.withLock({ requests.last }) else { return }
        let receipts = BridgeReceipts(directory: URL(fileURLWithPath: request.receipts, isDirectory: true))
        process.end(request.id, receipts: receipts, succeeded: error == nil)
        coordinator.peerFinished(request.id, error: error)
    }
}

final class Harness: @unchecked Sendable {
    let receipts: BridgeReceipts
    let coordinator: BridgeCoordinator
    var made: [FakePeer] = []
    var progress: [Double] = []

    init(_ limits: BridgeLimits = BridgeLimits(launch: 0.8, inactivity: 0.8, ceiling: 10, settle: 0.5, retire: 0.3)) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        receipts = BridgeReceipts(directory: root.appendingPathComponent("ContinuumBridge-v1"))
        coordinator = BridgeCoordinator(limits: limits)
    }

    func refresh(_ behaviors: [FakePeer.Behavior] = [.succeed], launch: FakePeer.Launch = .normal) async -> String? {
        do {
            try await coordinator.refresh(intent: "Refresh", mangledName: "T", receipts: receipts, makeSession: {
                let peer = FakePeer(self.coordinator, launch: launch, behaviors)
                self.made.append(peer)
                return peer
            }, progress: { self.progress.append($0) })
            return nil
        } catch { return error.localizedDescription }
    }
}

func require(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition { fatalError("FAIL (line \(line)): " + message) }
}

func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

@main
struct BridgeLifecycleTests {
    static let unresolved = "Another refresh is in progress or its outcome is unresolved."

    static func main() async throws {
        let args = CommandLine.arguments
        if args.count == 4 { return try await childProcess(args[1], URL(fileURLWithPath: args[2]), args[3]) }
        try await terminalResults()
        try await notSent()
        try await limits()
        try await cancellation()
        try await lostReplies()
        try await correlation()
        try await lifetime()
        try await receiptStorage()
        try await peerProcess()
        try invalidRefreshGateLock()
        print("All bridge lifecycle tests passed with a fake transport.")
    }

    // Used by run_bridge_tests.py with a process that is really killed.
    static func childProcess(_ mode: String, _ home: URL, _ id: String) async throws {
        let receipts = BridgeReceipts(directory: home.appendingPathComponent("ContinuumBridge-v1"))
        if mode == "hold" || mode == "holdFinished" {
            try receipts.prepare()
            try await receipts.offer(id, reusingPeer: false, within: 0)
            let peer = BridgePeer()
            try await peer.begin(id, receipts: receipts)
            if mode == "holdFinished" { peer.end(id, receipts: receipts, succeeded: true) }
            print("READY"); fflush(stdout)
            while true { await pause(60) }
        }
        let found = "\(try receipts.evidence(id)) \(RefreshGate.sideStoreRefreshIsRunning(home: home) ? "blocked" : "open")"
        require(found == mode, "expected \(mode), found \(found)")
    }

    static func terminalResults() async throws {
        let h = Harness()
        require(await h.refresh([.fail, .succeed]) == "no VPN", "reported failure reaches the caller")
        await pause(0.8)
        require(h.made[0].terminated == 0, "peer left running after a failure")
        // Admission must not depend on finding the old receipt.
        h.receipts.withdraw(h.made[0].requests[0].id)
        require(await h.refresh() == nil, "a definite failure must not block the next refresh")
        require(h.made.count == 1 && h.made[0].terminated == 0, "peer reused after failure, not doubled or killed")
        print("PASS: definite failure, then admitted retry on the same peer")
    }

    static func notSent() async throws {
        for launch in [FakePeer.Launch.never, .throwsError, .disconnects] {
            let h = Harness()
            require(await h.refresh(launch: launch) != nil, "launch failure is reported")
            require(h.made[0].sent == 0 && h.made[0].terminated == 1, "nothing sent; idle peer closed")
            require(await h.refresh() == nil, "launch failure must not block the next refresh")
        }
        let blocked = Harness()
        try blocked.receipts.prepare()
        let other = try blocked.receipts.residentLease()
        for _ in 1...2 {
            require(await blocked.refresh()?.contains("still open") == true, "another live refresh process blocks sending")
        }
        require(blocked.made[0].sent == 0, "no second concurrent refresh")
        other?.release()
        require(await blocked.refresh() == nil, "admitted once the other process is gone")
        print("PASS: launch timeout, error, early disconnect and foreign process are definite")
    }

    static func limits() async throws {
        let steady = Harness()
        require(await steady.refresh([.beating(12)]) == nil, "progress keeps a long refresh alive")
        require(steady.progress.count == 12 && steady.progress.last == 1, "progress forwarded")

        let capped = Harness(BridgeLimits(launch: 0.8, inactivity: 0.8, ceiling: 0.5, settle: 0.1, retire: 0.2))
        require(await capped.refresh([.beating(20)]) != nil, "ceiling applies despite progress")

        let stalled = Harness()
        require(await stalled.refresh([.silent]) != nil, "silence times out")
        require(stalled.made[0].terminated == 0, "a possibly active refresh is never killed")
        require(await stalled.refresh() == unresolved, "running request blocks another")
        stalled.made[0].finishLate(nil)
        require(await stalled.refresh() == nil, "late report settles the same request")
        require(stalled.made.count == 1, "still one peer")
        print("PASS: inactivity, ceiling, unresolved latch, late report")
    }

    static func cancellation() async throws {
        let h = Harness(BridgeLimits(launch: 5, inactivity: 5, ceiling: 5, settle: 0.3, retire: 0.2))
        let launching = Task { await h.refresh(launch: .never) }
        await pause(0.1)
        launching.cancel()
        require(await launching.value != nil && h.made[0].terminated == 1, "cancelled launch ends promptly")

        let running = Task { await h.refresh([.silent]) }
        await pause(0.2)
        running.cancel()
        require(await running.value?.contains("may still be running") == true, "cancel stops waiting only")
        require(h.made[1].terminated == 0, "cancel does not kill the refresh")
        require(await h.refresh() == unresolved, "cancelled but running request stays unresolved")
        h.made[1].finishLate("failed later")
        require(await h.refresh() == nil, "late failure also settles it")

        // Withdrawn before the peer accepted: definite, and it can never start late.
        let idle = Harness(BridgeLimits(launch: 5, inactivity: 5, ceiling: 5, settle: 0.3, retire: 5))
        let queued = Task { await idle.refresh([.ignoreRequest]) }
        await pause(0.2)
        queued.cancel()
        require(await queued.value?.contains("did not start") == true, "unaccepted request is definite")
        let old = idle.made[0].requests[0]
        do {
            try await idle.made[0].process.begin(old.id, receipts: idle.receipts)
            fatalError("withdrawn request started late")
        } catch {}
        require(await idle.refresh() == nil, "admitted after withdrawal")
        print("PASS: cancellation before launch, before acceptance, and while running")
    }

    static func lostReplies() async throws {
        let ok = Harness()
        require(await ok.refresh([.crash(.succeeded)]) == nil, "receipt recovers a lost success")
        let bad = Harness()
        require(await bad.refresh([.crash(.failed)])?.contains("reported that the refresh failed") == true, "receipt recovers a lost failure")
        require(await bad.refresh() == nil, "admitted after a recovered failure")
        let died = Harness()
        require(await died.refresh([.crash(.accepted)])?.contains("closed during the refresh") == true, "crash is not reported as success")
        require(await died.refresh() == nil && died.made.count == 2, "a dead peer does not block a new one")

        // Disconnected, yet the process is alive and still working.
        let alive = Harness()
        let task = Task { await alive.refresh([.silent]) }
        await pause(0.3)
        alive.made[0].disconnect()
        require(await task.value == "connection lost", "disconnect alone proves nothing")
        require(await alive.refresh() == unresolved, "live process still blocks")
        alive.made[0].exit()
        alive.made[0].finishLate(nil)
        require(await alive.refresh() == nil && alive.made.count == 2, "its receipt settles the request")
        print("PASS: lost success, lost failure, crash, and live disconnected peer")
    }

    static func correlation() async throws {
        let foreign = Harness()
        require(await foreign.refresh([.foreign]) == nil, "report for another request ignored")
        let duplicate = Harness()
        require(await duplicate.refresh([.duplicate]) == "first", "first terminal report wins")
        let first = foreign.made[0].requests[0].id
        foreign.coordinator.peerProgress(0.5, request: first)
        require(foreign.progress.isEmpty, "progress after completion ignored")

        let busy = Harness()
        async let a = busy.refresh([.beating(4)])
        async let b = busy.refresh([.beating(4)])
        let results = await [a, b]
        require(results.filter { $0 == nil }.count == 1 && results.contains(unresolved), "one of two concurrent requests")
        for text in ["", "RefreshAllIntent", #"{"schema":2,"id":"x","intent":"y","receipts":"/"}"#] {
            do { _ = try BridgeRequest.decode(text); fatalError("invalid request accepted") } catch {}
        }
        print("PASS: request correlation, duplicates, concurrency, invalid requests")
    }

    static func lifetime() async throws {
        let h = Harness()
        require(await h.refresh() == nil && h.made[0].terminated == 0, "drain period before closing")
        await pause(0.8)
        require(h.made[0].terminated == 1, "idle peer closed after success")
        require(await h.refresh() == nil && h.made.count == 2, "new peer after retirement")
        require(await h.refresh([]) == nil && h.made.count == 2, "request during drain reuses the peer")
        await pause(0.8)
        require(h.made[1].terminated == 1, "closed once, after the last refresh")

        let long = Harness(BridgeLimits(launch: 0.8, inactivity: 0.8, ceiling: 10, settle: 0.5, retire: 0.2))
        require(await long.refresh([.succeed, .beating(8)]) == nil, "first")
        require(await long.refresh() == nil, "an earlier retirement never ends a later refresh")
        require(long.made[0].terminated == 0, "an earlier retirement never ends a later refresh")
        print("PASS: retirement, reuse, no retirement during a refresh")
    }

    static func receiptStorage() async throws {
        let h = Harness()
        let r = h.receipts
        try r.prepare(); try r.prepare()
        let id = UUID().uuidString
        try await r.offer(id, reusingPeer: false, within: 0)
        try r.accept(id)
        do { try r.accept(id); fatalError("accepted twice") } catch {}
        require(try r.evidence(id) == .peerExited, "accepted with no live process")
        try Data("damaged".utf8).write(to: r.directory.appendingPathComponent(id + ".json"))
        require(try r.evidence(id) == .peerExited, "damaged receipt is never success")
        let held = try r.residentLease()
        require(try r.evidence(id) == .running, "damaged receipt with a live process stays unresolved")
        held?.release()
        do { _ = try r.evidence("../escape"); fatalError("path accepted") } catch {}
        let missing = BridgeReceipts(directory: URL(fileURLWithPath: "/nonexistent/home/ContinuumBridge-v1"))
        do { try missing.prepare(); fatalError("created a SideStore home") } catch {}
        let link = Harness()
        try link.receipts.prepare()
        try FileManager.default.createSymbolicLink(at: link.receipts.directory.appendingPathComponent("peer.lock"),
                                                   withDestinationURL: r.directory.appendingPathComponent("peer.lock"))
        do { _ = try link.receipts.residentLease(); fatalError("symbolic lock accepted") } catch {}
        print("PASS: receipt phases, damage, path and storage checks")
    }

    static func invalidRefreshGateLock() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = home.appendingPathComponent("ContinuumBridge-v1")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let lock = directory.appendingPathComponent("peer.lock")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        require(RefreshGate.sideStoreRefreshIsRunning(home: home), "invalid lock must deny manager launch")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: directory)
        require(RefreshGate.sideStoreRefreshIsRunning(home: home), "symbolic lock must deny manager launch")
        print("PASS: invalid refresh gate locks fail closed")
    }

    static func peerProcess() async throws {
        let h = Harness()
        let r = h.receipts
        try r.prepare()
        let one = UUID().uuidString, two = UUID().uuidString
        try await r.offer(one, reusingPeer: false, within: 0)
        let peer = BridgePeer()
        try await peer.begin(one, receipts: r)
        do { try await peer.begin(two, receipts: r); fatalError("two requests in one peer") } catch {}
        require(try r.residentLease() == nil, "lock held while running")
        peer.hostDisconnected()
        require(try r.residentLease() == nil, "lock kept until the running refresh ends")
        peer.end(one, receipts: r, succeeded: true)
        require(try r.evidence(one) == .succeeded, "receipt kept")
        let free = try r.residentLease()
        require(free != nil, "lock released once idle without a host")
        free?.release()
        print("PASS: one request per process; lock follows real activity")
    }
}
