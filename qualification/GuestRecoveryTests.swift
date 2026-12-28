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
    var fence: ContinuumFence {
        ContinuumFence(root: root, boot: { [unowned self] in
            lock.lock(); defer { lock.unlock() }
            return .init(id: bootID, uptime: uptime)
        })
    }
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
        try markRunningPersistenceFailure()
        try boundedFileGuards()
        try bootIdentityPreservation()
        try closeRegistryWiring()
        try pidCallbackIsolation()
        try closePollUnavailableStatus()
        try centralizedLaunchAdmission()
        try dispatchStamp()
        try pendingRecoveryAdmission()
        print("PASS: guest recovery, launch stages, restart evidence, contention, maintenance, registries, close poll, launch admission, dispatch stamp, pending recovery admission")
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

    static func markRunningPersistenceFailure() throws {
        let w = World()
        let host = w.host(10)
        let token = try host.reserve("a")
        check(host.markRequested("a", token: token), "requested")
        let recordsDir = w.root.appendingPathComponent("ContinuumGuests-v1")
        let backup = w.root.appendingPathComponent("ContinuumGuests-v1-backup")
        try FileManager.default.moveItem(at: recordsDir, to: backup)
        try Data("not-a-directory".utf8).write(to: recordsDir)
        check(!host.markRunning("a", token: token, pid: 101), "markRunning fails when save fails")
        try FileManager.default.removeItem(at: recordsDir)
        try FileManager.default.moveItem(at: backup, to: recordsDir)
        check(try host.status().sessions.first?.phase == .starting, "in-memory state does not advance to running")
        host.markUnknown("a", token: token)
        check(try host.status().sessions.first?.phase == .needsRestart, "identity not recorded without disk persistence")
        w.gone = [10, 101]
        host.reconcile()
        check(try w.guests()["a"] == token, "unpersisted PID cannot release requested reservation")
    }

    static func boundedFileGuards() throws {
        let w = World()
        let token = try launch(w.host(10), "a", pid: 101)
        let good = try Data(contentsOf: w.recordURL(token))
        let external = w.root.appendingPathComponent("external-record.json")
        try good.write(to: external)
        try FileManager.default.removeItem(at: w.recordURL(token))
        check(symlink(external.path, w.recordURL(token).path) == 0, "create record symlink")
        w.gone = [10, 101]
        w.host(20).reconcile()
        check(try w.guests()["a"] == token, "symlinked record is ignored")
        try FileManager.default.removeItem(at: w.recordURL(token))
        try Data(repeating: 0x20, count: 65_537).write(to: w.recordURL(token))
        w.host(20).reconcile()
        check(try w.guests()["a"] == token, "oversized record is ignored")

        let m = World()
        let observer = m.host(10)
        _ = observer.denial("warmup")
        let lease = try m.fence.beginMaintenance()
        try lease.markDispatched()
        let seenURL = m.root.appendingPathComponent("ContinuumMaintenanceSeen-v1.json")
        let seenTarget = m.root.appendingPathComponent("seen-target.json")
        try Data("{}".utf8).write(to: seenTarget)
        check(symlink(seenTarget.path, seenURL.path) == 0, "create observation symlink")
        check(try observer.status().maintenance == .unresolved(restartObserved: false), "symlinked observation fails closed")
        var st = stat()
        check(lstat(seenURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK, "observation symlink is not overwritten")
        try FileManager.default.removeItem(at: seenURL)
        try Data(repeating: 0x7b, count: 16_385).write(to: seenURL)
        check(try observer.status().maintenance == .unresolved(restartObserved: false), "oversized observation fails closed")
        try FileManager.default.removeItem(at: seenURL)
        try Data("{bad".utf8).write(to: seenURL)
        check(try observer.status().maintenance == .unresolved(restartObserved: false), "corrupt observation fails closed")
        withExtendedLifetime(lease) {}

        // Symlinked owner lock file must fail closed on clearMaintenanceAfterRestart.
        let s = World()
        _ = s.host(10).denial("warmup")
        do { let temp = try s.fence.beginMaintenance(); try temp.markDispatched() }
        let marker = try s.fence.snapshot().maintenance!
        check(try s.host(10).status().maintenance == .unresolved(restartObserved: false), "initial observation")
        let ownerURL = s.root.appendingPathComponent("ContinuumFence-v1-owner-" + marker + ".lock")
        let decoy = s.root.appendingPathComponent("decoy-owner.lock")
        try Data().write(to: decoy)
        try FileManager.default.removeItem(at: ownerURL)
        check(symlink(decoy.path, ownerURL.path) == 0, "create owner symlink")
        s.uptime = 5
        do {
            try s.host(20).clearMaintenanceAfterRestart()
            check(false, "symlinked owner lock must fail closed")
        } catch {}
        check(try s.fence.snapshot().maintenance == marker, "maintenance marker preserved")
    }

    static func bootIdentityPreservation() throws {
        // Mismatched bootID availability is inconclusive.
        let a = ContinuumBootStamp(bootID: "A", uptime: 1000)
        let nilProbe = ContinuumProbe(processID: 2, bootID: nil, uptime: { 5 }, isGone: { _ in false })
        check(!a.predatesRestart(nilProbe), "bootID to nil must not imply restart")
        let n = ContinuumBootStamp(bootID: nil, uptime: 1000)
        let idProbe = ContinuumProbe(processID: 2, bootID: "A", uptime: { 5 }, isGone: { _ in false })
        check(!n.predatesRestart(idProbe), "nil to bootID must not imply restart")

        // Observation preserves reliable bootID when later probe returns nil.
        let w = World()
        w.bootID = "BOOT-A"
        let hostA = w.host(10)
        _ = hostA.denial("warmup")
        do { let lease = try w.fence.beginMaintenance(); try lease.markDispatched() }
        check(try hostA.status().maintenance == .unresolved(restartObserved: false), "record BOOT-A")
        w.bootID = nil
        w.uptime = 5
        check(try w.host(20).status().maintenance == .unresolved(restartObserved: false), "nil bootID does not imply restart")
        let seenURL = w.root.appendingPathComponent("ContinuumMaintenanceSeen-v1.json")
        let seenText = String(decoding: try Data(contentsOf: seenURL), as: UTF8.self)
        check(seenText.contains("BOOT-A"), "reliable bootID preserved on disk")
        w.bootID = "BOOT-B"
        w.uptime = 90_000
        check(try w.host(20).status().maintenance == .unresolved(restartObserved: true), "new bootID proves restart")

        // Earliest uptime watermark is preserved instead of sliding forward.
        let u = World()
        u.bootID = nil
        u.uptime = 1000
        let first = u.host(10)
        _ = first.denial("warmup")
        do { let lease = try u.fence.beginMaintenance(); try lease.markDispatched() }
        check(try first.status().maintenance == .unresolved(restartObserved: false), "record initial uptime")
        let initialData = try Data(contentsOf: u.root.appendingPathComponent("ContinuumMaintenanceSeen-v1.json"))
        u.uptime = 5000
        check(try first.status().maintenance == .unresolved(restartObserved: false), "later uptime still pending")
        let afterData = try Data(contentsOf: u.root.appendingPathComponent("ContinuumMaintenanceSeen-v1.json"))
        check(initialData == afterData, "earliest observation stamp preserved")
    }

    static func closeRegistryWiring() throws {
        let registry = WarmCloseRegistry()
        var closed: [String] = []
        registry.set(container: "a", token: "old") { closed.append("old") }
        registry.set(container: "a", token: "new") { closed.append("new") }
        registry.clear(container: "a", token: "old")
        check(registry.hasHandler(container: "a", token: "new"), "stale clear leaves new handler")
        check(registry.requestClose(container: "a"), "new handler runs")
        check(closed == ["new"], "only new handler invoked")
        check(!registry.requestClose(container: "missing"), "missing container returns false")

        // Wire coordinator release & reconcile directly into WarmCloseRegistry.
        let w = World()
        let host = WarmSessionCoordinator(
            root: w.root,
            probe: ContinuumProbe(
                processID: 10,
                bootID: nil,
                uptime: { w.lock.lock(); defer { w.lock.unlock() }; w.uptime += 0.001; return w.uptime },
                isGone: { w.lock.lock(); defer { w.lock.unlock() }; return w.gone.contains($0) }
            ),
            onSessionEnded: { container, token in
                registry.clear(container: container, token: token)
            }
        )
        let t1 = try launch(host, "a", pid: 101)
        registry.set(container: "a", token: t1) { closed.append(t1) }
        check(host.release("a", token: t1), "release succeeds")
        check(!registry.hasHandler(container: "a", token: t1), "release removes handler")

        let t2 = try launch(host, "b", pid: 102)
        registry.set(container: "b", token: t2) { closed.append(t2) }
        w.gone.insert(102)
        host.reconcile()
        check(!registry.hasHandler(container: "b", token: t2), "reconcile removes dead session handler")
    }

    static func pidCallbackIsolation() throws {
        let callbacks = WarmPIDCallbackRegistry()
        var events: [String] = []
        callbacks.set(dataUUID: "uuid-a") { pid, error in
            events.append("a:\(pid):\(error != nil)")
        }
        callbacks.set(dataUUID: "uuid-b") { pid, error in
            events.append("b:\(pid):\(error != nil)")
        }
        check(callbacks.hasPending(dataUUID: "uuid-a") && callbacks.hasPending(dataUUID: "uuid-b"), "both pending")
        check(callbacks.complete(dataUUID: "uuid-b", pid: 202, error: nil), "complete b")
        check(events == ["b:202:false"], "only b invoked")
        check(callbacks.hasPending(dataUUID: "uuid-a") && !callbacks.hasPending(dataUUID: "uuid-b"), "a stays pending")
        let err = NSError(domain: "ContinuumTest", code: 1)
        check(callbacks.complete(dataUUID: "uuid-a", pid: 0, error: err), "complete a with error")
        check(events == ["b:202:false", "a:0:true"], "a receives its own error")
        check(!callbacks.complete(dataUUID: "uuid-a", pid: 101, error: nil), "no double completion")
    }

    static func closePollUnavailableStatus() throws {
        check(!WarmClosePoll.allTargetsClosed(targets: ["a"], status: nil), "nil status is never closed")
        let runningA = WarmSessionCoordinator.Status(
            sessions: [.init(id: "a", phase: .running, ownedHere: true)],
            maintenance: .idle
        )
        let runningB = WarmSessionCoordinator.Status(
            sessions: [.init(id: "b", phase: .running, ownedHere: true)],
            maintenance: .idle
        )
        check(!WarmClosePoll.allTargetsClosed(targets: ["a"], status: runningA), "target still present")
        check(WarmClosePoll.allTargetsClosed(targets: ["a"], status: runningB), "target absent in valid status")
        check(!WarmClosePoll.allTargetsClosed(targets: ["a", "b"], status: runningB), "partial close is not closed")
    }

    static func centralizedLaunchAdmission() throws {
        let w = World()
        let host = w.host(10)
        var sideStorePresent = false
        let adapter = WarmLaunchAdmission(
            sideStoreAvailable: { sideStorePresent },
            coordinatorDenial: { mode in
                mode == .signingManager ? host.signingManagerDenial() : host.directLaunchDenial()
            }
        )
        check(adapter.failureMessage(for: .signingManager) == "Built-in signing manager unavailable.", "missing signing manager denied")
        check(adapter.failureMessage(for: .directLaunch) == nil, "idle direct launch allowed")
        sideStorePresent = true
        check(adapter.failureMessage(for: .signingManager) == nil, "idle signing manager allowed")

        let token = try launch(host, "a", pid: 101)
        check(adapter.failureMessage(for: .signingManager)?.contains("Close all open apps") == true, "open guest denies signing manager")
        check(adapter.failureMessage(for: .directLaunch)?.contains("single-app mode") == true, "open guest denies direct launch")
        w.gone.insert(101)
        check(adapter.failureMessage(for: .signingManager) == nil, "reconciled dead guest allows signing manager")
        check(host.release("a", token: token) == true, "already released")

        let lease = try w.fence.beginMaintenance()
        check(adapter.failureMessage(for: .signingManager) == WarmSessionCoordinator.Denial.maintenance.localizedDescription, "maintenance denies signing manager")
        check(adapter.failureMessage(for: .directLaunch) == WarmSessionCoordinator.Denial.maintenance.localizedDescription, "maintenance denies direct launch")
        withExtendedLifetime(lease) {}

        let broken = WarmLaunchAdmission(sideStoreAvailable: { true }, coordinatorDenial: { _ in .storage })
        check(broken.failureMessage(for: .signingManager)?.contains("could not be read") == true, "storage failure denies signing manager")
        check(broken.failureMessage(for: .directLaunch)?.contains("could not be read") == true, "storage failure denies direct launch")
    }

    // The first restart counts even if no host looked before it.
    static func dispatchStamp() throws {
        func pending(_ before: String?, _ after: String?, uptime: Double) throws -> (World, WarmSessionCoordinator) {
            let w = World(); w.bootID = before
            _ = w.host(10).denial("a")
            do { let lease = try w.fence.beginMaintenance(); try lease.markDispatched() }
            w.bootID = after; w.uptime = uptime
            return (w, w.host(20))
        }
        for (before, after, uptime) in [("A", "B", 90_000), (nil, nil, 5)] as [(String?, String?, Double)] {
            let (w, host) = try pending(before, after, uptime: uptime)
            check(try host.status().maintenance == .unresolved(restartObserved: true), "restart before the first look")
            w.uptime = 90_000_000
            check(try host.status().maintenance == .unresolved(restartObserved: true), "finding is kept")
            try host.clearMaintenanceAfterRestart()
            check(try host.status().maintenance == .idle, "cleared after one restart")
        }
        for (before, after, uptime) in [("A", "A", 5), (nil, nil, 90_000), ("A", nil, 5), (nil, "B", 5)] as [(String?, String?, Double)] {
            let (w, host) = try pending(before, after, uptime: uptime)
            check(try host.status().maintenance == .unresolved(restartObserved: false), "same boot or inconclusive")
            do { try host.clearMaintenanceAfterRestart(); check(false, "no evidence") } catch {}
            withExtendedLifetime(w) {}
        }
        // Proof from the stamp does not overwrite a file it cannot read.
        let (w, host) = try pending("A", "B", uptime: 5)
        let seen = w.root.appendingPathComponent("ContinuumMaintenanceSeen-v1.json")
        try Data("{bad".utf8).write(to: seen)
        check(try host.status().maintenance == .unresolved(restartObserved: true), "stamp is independent evidence")
        check(try Data(contentsOf: seen) == Data("{bad".utf8), "unreadable evidence preserved")
    }

    static func pendingRecoveryAdmission() throws {
        let w = World(), host = w.host(10)
        check(host.signingManagerDenial() == nil, "idle")
        do {
            let lease = try w.fence.beginMaintenance()
            check(host.signingManagerDenial() == .maintenance, "live reservation")
            check(host.denial("a") == .maintenance, "live reservation is not cleared")
            try lease.markDispatched()
            check(host.signingManagerDenial() == .maintenance, "live sender")
            withExtendedLifetime(lease) {}
        }
        check(host.signingManagerDenial() == nil, "store may open to check a pending write")
        check(host.directLaunchDenial() == .maintenance && host.denial("a") == .maintenance, "apps still wait")
        let marker = try w.fence.snapshot()
        check(marker.maintenance != nil && marker.maintenanceStage == .dispatched, "opening settles nothing")
        do { _ = try w.fence.beginMaintenance(); check(false, "store cannot write while pending") } catch {}
        try FileManager.default.removeItem(at: w.root.appendingPathComponent("ContinuumFence-v1-owner-" + marker.maintenance! + ".lock"))
        check(host.signingManagerDenial() == .maintenance, "missing owner evidence fails closed")
        // A crash during an upload leaves an unsent reservation behind.
        for admit in [{ $0.denial("a") }, { $0.directLaunchDenial() }, { $0.signingManagerDenial() }] as [(WarmSessionCoordinator) -> WarmSessionCoordinator.Denial?] {
            let u = World(), later = u.host(10)
            _ = later.denial("a")
            do { let lease = try u.fence.beginMaintenance(); withExtendedLifetime(lease) {} }
            check(admit(later) == nil, "abandoned unsent work does not block")
        }
    }
}
