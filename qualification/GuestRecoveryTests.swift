import Foundation

private func check(_ value: @autoclosure () throws -> Bool, _ message: String, line: UInt = #line) {
    guard (try? value()) == true else {
        FileHandle.standardError.write(Data("FAIL line \(line): \(message)\n".utf8))
        exit(1)
    }
}

// Simulated kernel facts. Process death and restarts are injected; the files
// and the coordination fence are real.
private final class World: @unchecked Sendable {
    let lock = NSLock()
    var gone: Set<Int32> = []
    var uptime = 1000.0
    var bootID: String? = nil
    let root: URL
    init() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    func host(_ pid: Int32) -> WarmSessionCoordinator {
        WarmSessionCoordinator(root: root, probe: ContinuumProbe(
            processID: pid, bootID: bootID,
            uptime: { [unowned self] in lock.lock(); defer { lock.unlock() }; uptime += 0.001; return uptime },
            isGone: { [unowned self] in lock.lock(); defer { lock.unlock() }; return gone.contains($0) }))
    }
    var fence: ContinuumFence { ContinuumFence(root: root) }
    func guests() throws -> [String: String] { try fence.snapshot().guests }
    func recordCount() -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("ContinuumGuests-v1").path)) ?? []).count
    }
    func recordURL(_ token: String) -> URL { root.appendingPathComponent("ContinuumGuests-v1/" + token + ".json") }
}

private func launch(_ host: WarmSessionCoordinator, _ container: String, pid: Int32) throws -> String {
    let token = try host.reserve(container)
    check(host.markRequested(container, token: token), "launch requested")
    check(host.markRunning(container, token: token, pid: pid), "launch identified")
    return token
}

@main
struct GuestRecoveryTests {
    static func main() throws {
        try hostDeath()
        try unidentifiedLaunch()
        try preparedLaunch()
        try restart()
        try abandonedStart()
        try terminationWithoutCallback()
        try staleLocalSlot()
        try contention()
        try denials()
        try untrustedRecords()
        try persistenceFailure()
        try maintenance()
        try concurrentHosts()
        print("PASS: guest recovery, launch stages, restart evidence, contention, maintenance")
    }

    static func hostDeath() throws {
        let w = World()
        let first = w.host(10)
        _ = try launch(first, "a", pid: 101)
        _ = try launch(first, "b", pid: 102)
        _ = try launch(first, "c", pid: 103)
        // The host is killed; two guests outlive it.
        w.gone = [10, 101]
        let second = w.host(20)
        second.reconcile()
        check(try Set(w.guests().keys) == ["b", "c"], "only the dead guest is released")
        check(second.denial("b") == .inUse, "surviving container stays reserved")
        check(try second.status().sessions.allSatisfy { $0.phase == .elsewhere && !$0.ownedHere }, "survivors are foreign")
        do { _ = try w.fence.beginMaintenance(); check(false, "renewal must wait") } catch {}
        w.gone = [10, 101, 102, 103]
        check(!second.isMultitasking(), "all guests ended")
        check(w.recordCount() == 0, "evidence removed")
        let lease = try w.fence.beginMaintenance()
        try lease.markDispatched(); try lease.finish()
    }

    static func unidentifiedLaunch() throws {
        let w = World()
        let first = w.host(10)
        let token = try first.reserve("a")
        check(first.markRequested("a", token: token), "requested")
        first.markUnknown("a", token: token)
        check(try first.status().sessions.first?.phase == .needsRestart, "no identity to observe")
        w.gone = [10]
        let second = w.host(20)
        second.reconcile()
        w.uptime += 1_000_000
        second.reconcile()
        check(try w.guests()["a"] == token, "host death and elapsed time are not guest termination")
    }

    static func preparedLaunch() throws {
        let w = World()
        _ = try w.host(10).reserve("a")
        let other = w.host(20)
        other.reconcile()
        check(try w.guests().count == 1, "live host is still preparing")
        w.gone = [10]
        other.reconcile()
        check(try w.guests().isEmpty, "unsent launch of a dead host")
        _ = try w.host(30).reserve("a")
        w.host(30).reconcile()
        check(try w.guests().isEmpty, "a new process reusing the host PID proves the old one ended")
    }

    static func restart() throws {
        let v = World()
        let host = v.host(10)
        let sent = try host.reserve("a")
        check(host.markRequested("a", token: sent), "requested")
        v.uptime = 5
        v.host(20).reconcile()
        check(try v.guests().isEmpty, "lower uptime proves a restart")

        let b = World()
        b.bootID = "A"
        let before = b.host(10)
        let late = try before.reserve("a")
        check(before.markRequested("a", token: late), "requested")
        b.uptime = 5
        b.host(20).reconcile()
        check(try b.guests().count == 1, "same boot identity wins over the clock")
        b.bootID = "B"
        b.uptime = 90_000
        b.host(20).reconcile()
        check(try b.guests().isEmpty, "new boot identity proves a restart")
    }

    static func abandonedStart() throws {
        let w = World()
        let host = w.host(10)
        let token = try host.reserve("a")
        check(!host.markRunning("a", token: token, pid: 101), "identity before request is rejected")
        check(host.markRequested("a", token: token), "requested")
        check(!host.markRequested("a", token: token), "requested once")
        host.markUnknown("a", token: token)
        check(!host.markRunning("a", token: token, pid: 101), "closed session is not revived")
        host.reconcile()
        check(try host.status().sessions.first?.phase == .closing, "identity kept for the closing guest")
        w.gone = [101]
        host.reconcile()
        check(try w.guests().isEmpty && !host.isMultitasking(), "released after termination")
        check(!host.markRunning("a", token: token, pid: 0), "no identity")
    }

    static func terminationWithoutCallback() throws {
        let w = World()
        let host = w.host(10)
        let old = try launch(host, "a", pid: 101)
        w.gone = [101]
        check(host.denial("a") == nil, "relaunch is admitted without any callback")
        let new = try launch(host, "a", pid: 102)
        check(host.release("a", token: old), "late callback settles")
        check(try w.guests()["a"] == new, "late callback cannot release the new session")
        check(host.isUsing("a"), "new session stays local")
    }

    static func staleLocalSlot() throws {
        let w = World()
        let first = w.host(10)
        let token = try launch(first, "a", pid: 101)
        w.gone = [101]
        w.host(20).reconcile()
        check(try w.guests().isEmpty, "another host reconciled it")
        check(first.release("a", token: token), "already reconciled")
        check(!first.isMultitasking(), "local slot is not leaked")
        _ = try launch(first, "b", pid: 102)
        w.gone = [101, 102]
        w.host(20).reconcile()
        check(!first.isUsing("b"), "a sweep also frees the local slot")

        // A live host saves its record before it reserves. Leave that alone.
        let pending = try launch(first, "c", pid: 103)
        let record = try Data(contentsOf: w.recordURL(pending))
        check(first.release("c", token: pending), "released")
        try record.write(to: w.recordURL(pending))
        w.host(20).reconcile()
        check(w.recordCount() == 1, "live host may still reserve")
        w.gone.insert(10)
        w.host(20).reconcile()
        check(w.recordCount() == 0, "leftover of a dead host")
    }

    static func contention() throws {
        let w = World()
        let host = w.host(10)
        let token = try launch(host, "a", pid: 101)
        let fd = open(w.root.appendingPathComponent("ContinuumFence-v1.lock").path, O_RDWR)
        check(flock(fd, LOCK_EX) == 0, "hold fence")
        check(!host.release("a", token: token), "busy release reports failure")
        check(host.denial("b") == .storage, "unknown state is not admitted")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.015) { flock(fd, LOCK_UN) }
        check(host.release("a", token: token), "short contention is retried")
        close(fd)
        check(try w.guests().isEmpty, "released")
    }

    static func denials() throws {
        let w = World()
        let host = w.host(10)
        check(host.denial("") == .invalid, "empty container")
        for (i, name) in ["a", "b", "c"].enumerated() { _ = try launch(host, name, pid: Int32(101 + i)) }
        check(host.denial("a") == .inUse, "duplicate")
        check(host.denial("d") == .capacity, "full")
        do { _ = try host.reserve("d"); check(false, "fourth session") } catch { check(error as? WarmSessionCoordinator.Denial == .capacity, "typed") }
        check(w.recordCount() == 3, "a denied launch leaves nothing behind")
        let m = World()
        let idle = m.host(10)
        check(idle.denial("a") == nil, "initialized")
        let lease = try m.fence.beginMaintenance()
        check(idle.denial("a") == .maintenance, "maintenance")
        check(m.recordCount() == 0, "no record")
        withExtendedLifetime(lease) {}
    }

    static func untrustedRecords() throws {
        let w = World()
        let token = try launch(w.host(10), "a", pid: 101)
        w.gone = [10, 101]
        let good = try Data(contentsOf: w.recordURL(token))
        try Data("{".utf8).write(to: w.recordURL(token))
        w.host(20).reconcile()
        check(try w.guests().count == 1, "unreadable evidence")
        try FileManager.default.removeItem(at: w.recordURL(token))
        w.host(20).reconcile()
        check(try w.guests().count == 1, "missing evidence")
        try good.write(to: w.recordURL(UUID().uuidString))
        w.host(20).reconcile()
        check(try w.guests().count == 1, "evidence filed under another token")
        let text = String(decoding: good, as: UTF8.self).replacingOccurrences(of: "\"container\":\"a\"", with: "\"container\":\"z\"")
        try Data(text.utf8).write(to: w.recordURL(token))
        w.host(20).reconcile()
        check(try w.guests().count == 1, "evidence for another container")
    }

    static func persistenceFailure() throws {
        let w = World()
        let host = w.host(10)
        check(host.denial("a") == nil, "initialized")
        try Data().write(to: w.root.appendingPathComponent("ContinuumGuests-v1"))
        do { _ = try host.reserve("a"); check(false, "evidence is required") } catch { check(error as? WarmSessionCoordinator.Denial == .storage, "typed") }
        check(try w.guests().isEmpty && !host.isMultitasking(), "nothing reserved")
    }

    static func maintenance() throws {
        let w = World()
        let host = w.host(10)
        check(try host.status().maintenance == .idle, "idle")
        do {
            let lease = try w.fence.beginMaintenance()
            check(try host.status().maintenance == .reserved, "live owner")
            withExtendedLifetime(lease) {}
        }
        check(try host.status().maintenance == .recoveredBeforeDispatch, "unsent reservation")
        func dispatch() throws { let lease = try w.fence.beginMaintenance(); try lease.markDispatched() }
        try dispatch()
        check(try host.status().maintenance == .unresolved(restartObserved: false), "dispatched")
        do { try host.clearMaintenanceAfterRestart(); check(false, "no evidence") } catch {}
        w.uptime += 1_000_000
        check(try host.status().maintenance == .unresolved(restartObserved: false), "waiting is not evidence")
        w.uptime = 5
        let later = w.host(20)
        check(try later.status().maintenance == .unresolved(restartObserved: true), "restart seen")
        w.uptime += 9_000_000
        check(try later.status().maintenance == .unresolved(restartObserved: true), "evidence is kept")
        try later.clearMaintenanceAfterRestart()
        check(try later.status().maintenance == .idle, "cleared")
        // Missing owner evidence keeps the marker without hiding the status.
        let orphan = World()
        _ = orphan.host(10).denial("a")
        do { let lease = try orphan.fence.beginMaintenance(); withExtendedLifetime(lease) {} }
        let marker = try orphan.fence.snapshot().maintenance!
        try FileManager.default.removeItem(at: orphan.root.appendingPathComponent("ContinuumFence-v1-owner-" + marker + ".lock"))
        check(try orphan.host(10).status().maintenance == .unresolved(restartObserved: false), "owner missing")
        do { try orphan.host(10).clearMaintenanceAfterRestart(); check(false, "no evidence") } catch {}
        orphan.uptime = 5
        try orphan.host(20).clearMaintenanceAfterRestart()
        check(try orphan.fence.snapshot().maintenance == nil, "cleared after restart")

        // Evidence for one marker never applies to the next one.
        try dispatch()
        check(try later.status().maintenance == .unresolved(restartObserved: false), "new marker")
        do { try later.clearMaintenanceAfterRestart(); check(false, "no evidence") } catch {}
        // Not even when the first one finished by itself.
        let u = World()
        let observer = u.host(10)
        _ = observer.denial("a")
        let finished = try u.fence.beginMaintenance()
        try finished.markDispatched()
        check(try observer.status().maintenance == .unresolved(restartObserved: false), "first marker")
        try finished.finish()
        u.uptime = 5
        let next = try u.fence.beginMaintenance()
        try next.markDispatched()
        check(try u.host(20).status().maintenance == .unresolved(restartObserved: false), "evidence is per marker")
        withExtendedLifetime(next) {}
        // A live owner always contradicts restart evidence.
        let v = World()
        _ = v.host(10).denial("a")
        let lease = try v.fence.beginMaintenance()
        try lease.markDispatched()
        check(try v.host(10).status().maintenance == .unresolved(restartObserved: false), "seen")
        v.uptime = 5
        do { try v.host(20).clearMaintenanceAfterRestart(); check(false, "live owner contradicts evidence") } catch {}
        check(try v.fence.snapshot().maintenance != nil, "marker kept")
        withExtendedLifetime(lease) {}
    }

    static func concurrentHosts() throws {
        let w = World()
        let hosts = [w.host(10), w.host(20)]
        _ = hosts[0].denial("warmup")
        DispatchQueue.concurrentPerform(iterations: 40) { i in
            _ = try? hosts[i % 2].reserve("c\(i)")
            hosts[(i + 1) % 2].reconcile()
        }
        let count = try w.guests().count
        check(count > 0 && count <= 3, "shared limit")
        check(w.recordCount() == count, "one record per reservation")
    }
}
