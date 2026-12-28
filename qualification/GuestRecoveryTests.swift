import Foundation

private func check(_ value: @autoclosure () throws -> Bool, _ message: String, line: UInt = #line) {
    guard (try? value()) == true else {
        FileHandle.standardError.write(Data("FAIL line \(line): \(message)\n".utf8))
        exit(1)
    }
}

// The C lock that the direct launch path uses too.
private func lockChanges(_ root: URL) -> Int32 {
    TestLockAppChanges(root.appendingPathComponent("ContinuumAppChange-v1.lock").path)
}

// Runs one step in a separate process that shares only the files in `root`.
private func child(_ step: String, _ root: URL) throws -> (process: Process, output: FileHandle) {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = [step, root.path]
    process.standardOutput = pipe
    try process.run()
    return (process, pipe.fileHandleForReading)
}
private func outcome(_ step: String, _ root: URL) throws -> String {
    let (process, output) = try child(step, root)
    let text = String(decoding: output.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return text
}
private func runChild(_ step: String, _ root: URL) {
    let host = WarmSessionCoordinator(root: root, probe: ContinuumProbe(
        processID: getpid(), bootID: nil, uptime: { 5000 }, isGone: { getpgid($0) == -1 && errno == ESRCH }),
        lockAppChanges: { lockChanges(root) })
    func say(_ text: String) { FileHandle.standardOutput.write(Data(text.utf8)) }
    do {
        switch step {
        case "launch": _ = try host.reserve("a")
        case "prepare": _ = try host.beginPreparing(["a"]); say("holding"); sleep(60)
        case "hold": try host.changeApp(["a"]) { say("holding"); sleep(60) }
        default: try host.changeApp(["a"]) {}
        }
        say("done")
    } catch { say("\(error)") }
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
            isGone: { [unowned self] in lock.lock(); defer { lock.unlock() }; return gone.contains($0) }), lockAppChanges: { [root] in lockChanges(root) })
    }
    func bootStamp() -> ContinuumFence.BootStamp {
        lock.lock(); defer { lock.unlock() }
        return ContinuumFence.BootStamp(bootID: bootID, uptime: uptime)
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
        if CommandLine.arguments.count == 3 {
            return runChild(CommandLine.arguments[1], URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
        }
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
        try dispatchBootStampFirstReboot()
        try windowCloseAfterExit()
        try preparationAdmissionAndTweakKeys()
        try sharedTweakAdmission()
        try restartEvidencePreserved()
        try pendingRecoveryAdmission()
        try appFileChanges()
        try changeAdmission()
        try preparation()
        print("PASS: guest recovery, launch stages, restart evidence, dispatch boot stamps, contention, maintenance, registries, close poll, launch admission, window close, pending recovery admission, app file changes, change admission, preparation")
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
        func dispatch() throws { let lease = try w.fence.beginMaintenance(); try lease.markDispatched(boot: w.bootStamp()) }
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
        try finished.markDispatched(boot: u.bootStamp())
        check(try observer.status().maintenance == .unresolved(restartObserved: false), "first marker")
        try finished.finish()
        u.uptime = 5
        let next = try u.fence.beginMaintenance()
        try next.markDispatched(boot: u.bootStamp())
        check(try u.host(20).status().maintenance == .unresolved(restartObserved: false), "evidence is per marker")
        withExtendedLifetime(next) {}
        // A live owner always contradicts restart evidence.
        let v = World()
        _ = v.host(10).denial("a")
        let lease = try v.fence.beginMaintenance()
        try lease.markDispatched(boot: v.bootStamp())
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
        try lease.markDispatched(boot: m.bootStamp())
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
        do { let temp = try s.fence.beginMaintenance(); try temp.markDispatched(boot: s.bootStamp()) }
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
        let bootA = "11111111-1111-1111-1111-111111111111"
        let bootB = "22222222-2222-2222-2222-222222222222"
        // Mismatched bootID availability is inconclusive.
        let a = ContinuumBootStamp(bootID: bootA, uptime: 1000)
        let nilProbe = ContinuumProbe(processID: 2, bootID: nil, uptime: { 5 }, isGone: { _ in false })
        check(!a.predatesRestart(nilProbe), "bootID to nil must not imply restart")
        let n = ContinuumBootStamp(bootID: nil, uptime: 1000)
        let idProbe = ContinuumProbe(processID: 2, bootID: bootA, uptime: { 5 }, isGone: { _ in false })
        check(!n.predatesRestart(idProbe), "nil to bootID must not imply restart")

        // Legacy marker observation preserves reliable bootID when later probe returns nil.
        let w = World()
        w.bootID = bootA
        let hostA = w.host(10)
        _ = hostA.denial("warmup")
        let legacyToken = UUID().uuidString
        let legacyJSON = "{\"schema\":1,\"guests\":{},\"maintenance\":\"\(legacyToken)\",\"maintenanceStage\":\"dispatched\"}"
        try Data(legacyJSON.utf8).write(to: w.root.appendingPathComponent("ContinuumFence-v1.json"), options: .atomic)
        check(try hostA.status().maintenance == .unresolved(restartObserved: false), "record bootA")
        w.bootID = nil
        w.uptime = 5
        check(try w.host(20).status().maintenance == .unresolved(restartObserved: false), "nil bootID does not imply restart")
        let seenURL = w.root.appendingPathComponent("ContinuumMaintenanceSeen-v1.json")
        let seenText = String(decoding: try Data(contentsOf: seenURL), as: UTF8.self)
        check(seenText.contains(bootA), "reliable bootID preserved on disk")
        w.bootID = bootB
        w.uptime = 90_000
        check(try w.host(20).status().maintenance == .unresolved(restartObserved: true), "new bootID proves restart")

        // Legacy marker preserves earliest uptime watermark instead of sliding forward.
        let u = World()
        u.bootID = nil
        u.uptime = 1000
        let first = u.host(10)
        _ = first.denial("warmup")
        let legacyU = UUID().uuidString
        let legacyUJSON = "{\"schema\":1,\"guests\":{},\"maintenance\":\"\(legacyU)\",\"maintenanceStage\":\"dispatched\"}"
        try Data(legacyUJSON.utf8).write(to: u.root.appendingPathComponent("ContinuumFence-v1.json"), options: .atomic)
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
            lockAppChanges: { lockChanges(w.root) },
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

    // An app's files must not be replaced or deleted while it is open.
    static func appFileChanges() throws {
        let w = World(), host = w.host(10), other = w.host(20)
        check(host.changeDenial(["a"]) == nil && host.changeDenial([]) == nil, "nothing open")
        let token = try host.reserve("a")
        check(host.changeDenial(["a"]) == .inUse, "starting app")
        check(host.markRequested("a", token: token) && host.markRunning("a", token: token, pid: 100), "running")
        check(host.changeDenial(["x", "a"]) == .inUse, "any of the app's containers")
        check(host.changeDenial(["b"]) == nil, "another app is not blocked")
        check(other.changeDenial(["a"]) == .inUse, "opened by another host")
        check(try other.sessions() == other.status().sessions && other.sessions().first?.phase == .elsewhere, "same sessions as status")
        host.markUnknown("a", token: token)
        check(host.changeDenial(["a"]) == .inUse, "closing is not closed")
        w.lock.withLock { _ = w.gone.insert(100) }
        check(host.changeDenial(["a"]) == nil, "confirmed exit")
        let lost = try host.reserve("a")
        check(host.markRequested("a", token: lost), "requested")
        host.markUnknown("a", token: lost)
        check(host.changeDenial(["a"]) == .inUse, "unidentified app may still run")

        // Listing open apps must not use up the Renewal tab's one-time note.
        let u = World(), app = u.host(10)
        _ = app.denial("a")
        do { let lease = try u.fence.beginMaintenance(); withExtendedLifetime(lease) {} }
        check(app.denial("a") == nil, "unsent work cleared")
        check(try app.sessions().isEmpty && app.changeDenial(["a"]) == nil, "listed")
        check(try app.status().maintenance == .recoveredBeforeDispatch, "note kept for the Renewal tab")

        let bad = World(), reader = bad.host(10)
        _ = reader.denial("a")
        let state = try FileManager.default.contentsOfDirectory(at: bad.root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("ContinuumFence-v1") && $0.pathExtension == "json" }
        check(!state.isEmpty, "state file found")
        for file in state { try Data("broken".utf8).write(to: file) }
        check(reader.changeDenial(["a"]) == .storage, "unreadable state is not proof that nothing is open")
        check(!WarmClosePoll.allTargetsClosed(targets: ["a"], sessions: nil), "unreadable sessions are not closed")
        check(WarmClosePoll.allTargetsClosed(targets: ["a"], sessions: []), "no sessions left")
    }

    // Opening an app and changing its files exclude each other, also between
    // processes and whichever comes first.
    static func changeAdmission() throws {
        func denied(_ body: () throws -> Void) -> WarmSessionCoordinator.Denial? {
            do { try body(); return nil } catch { return error as? WarmSessionCoordinator.Denial }
        }
        let w = World(), host = w.host(10), other = w.host(20)
        var ran = 0
        let result = try host.changeApp(["a"]) { () -> Int in
            check(denied { _ = try other.reserve("a") } == .changing, "no launch in another host")
            check(denied { _ = try host.reserve("b") } == .changing, "no launch in this host")
            check(try outcome("launch", w.root) == "changing", "no launch in another process")
            check(try outcome("change", w.root) == "changing", "one change at a time")
            check(try w.guests().isEmpty, "nothing registered meanwhile")
            return 7
        }
        check(result == 7, "result returned")
        struct Undone: Error {}
        do { try host.changeApp(["a"]) { throw Undone() }; check(false, "error passed on") } catch { check(error is Undone, "own error") }

        // Launch first.
        // The child asks the real kernel, so the app needs a process that exists.
        let token = try launch(other, "a", pid: getpid())
        check(denied { try host.changeApp(["a"]) { ran += 1 } } == .inUse, "open in another host")
        check(try outcome("change", w.root) == "inUse", "open for another process")
        check(denied { try host.changeApp(["b"]) { ran += 10 } } == nil && ran == 10, "other apps can change")
        check(other.release("a", token: token), "closed")
        check(denied { try host.changeApp(["a"], alsoInUse: { true }) { ran += 1 } } == .inUse, "opened without a session")
        check(try outcome("change", w.root) == "done" && ran == 10, "released after every outcome")

        // A process that ends while it holds the lock does not keep it.
        let (holder, output) = try child("hold", w.root)
        check(output.readData(ofLength: 7) == Data("holding".utf8), "child holds")
        check(denied { _ = try host.reserve("a") } == .changing, "held by the child")
        kill(holder.processIdentifier, SIGKILL)
        holder.waitUntilExit()
        let next = try host.reserve("a")
        check(host.release("a", token: next), "reserved after the child ended")

        // Launches and changes at the same time never overlap.
        // Most attempts are refused, so a change is tried until ten have run.
        let counts = NSLock(); var overlaps = 0, changes = 0
        DispatchQueue.concurrentPerform(iterations: 4) { worker in
            let mine = worker % 2 == 0 ? host : other
            if worker < 2 {
                for _ in 0..<25 { if let token = try? mine.reserve("a") { usleep(200); mine.release("a", token: token) } }
                return
            }
            let deadline = Date(timeIntervalSinceNow: 30); var done = 0
            while done < 10 && Date() < deadline {
                try? mine.changeApp(["a"]) {
                    let before = try w.guests()["a"]; usleep(200); let after = try w.guests()["a"]
                    done += 1
                    counts.withLock { changes += 1; if before != nil || after != nil { overlaps += 1 } }
                }
            }
        }
        check(overlaps == 0 && changes == 20, "no overlap in \(changes) changes")

        // Without a working lock or a readable state nothing is changed.
        let bad = World(), reader = bad.host(10)
        try FileManager.default.createSymbolicLink(at: bad.root.appendingPathComponent("ContinuumAppChange-v1.lock"),
                                                   withDestinationURL: bad.root.appendingPathComponent("target"))
        check(denied { try reader.changeApp(["a"]) { ran += 1 } } == .storage, "lock unavailable")
        check(denied { _ = try reader.reserve("a") } == .storage, "no launch without the lock")
        let broken = World(), blind = broken.host(10)
        _ = blind.denial("a")
        try Data("broken".utf8).write(to: broken.root.appendingPathComponent("ContinuumFence-v1.json"))
        check(denied { try blind.changeApp(["a"]) { ran += 1 } } == .storage && ran == 10, "unreadable state")
    }

    // Signing changes an app's files before it counts as open.
    static func preparation() throws {
        func denied(_ body: () throws -> Void) -> WarmSessionCoordinator.Denial? {
            do { try body(); return nil } catch { return error as? WarmSessionCoordinator.Denial }
        }
        let w = World(), host = w.host(10), other = w.host(20)
        func change(_ apps: [String]) -> WarmSessionCoordinator.Denial? { denied { try host.changeApp(apps) {} } }

        // Signing first: the app cannot change or be signed twice; others can.
        let token = try other.beginPreparing(["a", "/Shared/A.app"])
        check(change(["a"]) == .changing && change(["x", "/Shared/A.app"]) == .changing, "being signed by another copy")
        check(denied { try other.changeApp(["a"]) {} } == .changing, "being signed by this copy")
        check(denied { _ = try host.beginPreparing(["a"]) } == .changing, "one signer at a time")
        check(change(["b"]) == nil, "other apps can change")
        check(!host.endPreparing(token) && change(["a"]) == .changing, "only the owner can end it")
        check(denied { _ = try host.reserve("a") } == .changing, "no launch while another copy signs")
        check(try denied { _ = try other.reserve("a") } == .changing && w.guests().isEmpty, "no launch before signing ends")
        check(other.endPreparing(token), "signed")
        let session = try other.reserve("a")
        check(change(["a"]) == .inUse, "opened after signing")
        check(other.release("a", token: session) && change(["a"]) == nil, "free after closing")
        check(!other.endPreparing(token), "ended once")

        // Change first: signing waits for it, also in another process.
        try host.changeApp(["a"]) {
            check(denied { _ = try other.beginPreparing(["a"]) } == .changing, "no signing during a change")
            check(try outcome("prepare", w.root) == "changing", "no signing in another process")
        }

        // Signing again needs a closed app; opening a second container does not.
        let open = try host.reserve("a")
        check(denied { _ = try other.beginPreparing(["a"], onlyIfClosed: true) } == .inUse, "open app not signed again")
        let second = try other.beginPreparing(["a"])
        check(other.endPreparing(second) && host.release("a", token: open), "closed")
        check(denied { _ = try other.beginPreparing(["a"], onlyIfClosed: true, alsoInUse: { true }) } == .inUse, "open without a session")

        // Only an owner that has ended is cleared.
        let lost = try other.beginPreparing(["a"])
        check(change(["a"]) == .changing, "live owner")
        w.lock.withLock { _ = w.gone.insert(20) }
        check(change(["a"]) == nil, "ended owner")
        check(!other.endPreparing(lost), "lost ownership is reported")
        _ = try host.beginPreparing(["a"])
        check(denied { try w.host(10).changeApp(["a"]) {} } == nil, "earlier process with this identifier")
        _ = try host.beginPreparing(["a"])
        w.lock.withLock { w.uptime = 1 }
        check(denied { try w.host(30).changeApp(["a"]) {} } == nil, "owner from before a restart")

        // A real process, killed while it signs.
        let r = World(), (holder, output) = try child("prepare", r.root)
        check(output.readData(ofLength: 7) == Data("holding".utf8), "child signs")
        check(try outcome("change", r.root) == "changing", "live process")
        kill(holder.processIdentifier, SIGKILL)
        holder.waitUntilExit()
        check(try outcome("change", r.root) == "done", "killed process")

        let bad = World(), reader = bad.host(10), folder = bad.root.appendingPathComponent("ContinuumPreparing-v1")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: folder.appendingPathComponent(UUID().uuidString + ".json"))
        check(denied { try reader.changeApp(["a"]) {} } == .storage, "unreadable owner")
        check(denied { _ = try reader.beginPreparing(["a"]) } == .storage, "unreadable owner stops signing")
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        check(denied { try reader.changeApp(["a"]) {} } == .storage, "unreadable folder")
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

    static func dispatchBootStampFirstReboot() throws {
        let bootA = "11111111-1111-1111-1111-111111111111"
        let bootB = "22222222-2222-2222-2222-222222222222"

        // 1. No prior UI observation + new boot (bootID): first reboot suffices.
        let w = World()
        w.bootID = bootA
        w.uptime = 1000
        _ = w.host(10).denial("warmup")
        do {
            let lease = try w.fence.beginMaintenance()
            try lease.markDispatched(boot: w.bootStamp())
        }
        // Device reboots before the Renewal tab is ever opened.
        w.bootID = bootB
        w.uptime = 90_000
        let postReboot = w.host(20)
        check(try postReboot.status().maintenance == .unresolved(restartObserved: true), "first reboot detected without prior UI observation")
        try postReboot.clearMaintenanceAfterRestart()
        let cleared = try w.fence.snapshot()
        check(cleared.maintenance == nil && cleared.maintenanceStage == nil && cleared.maintenanceBoot == nil, "cleared fence removes maintenanceBoot")

        // 2. No prior UI observation + new boot (bootID == nil, lower uptime): first reboot suffices and stays sticky.
        let u = World()
        u.bootID = nil
        u.uptime = 1000
        _ = u.host(10).denial("warmup")
        do {
            let lease = try u.fence.beginMaintenance()
            try lease.markDispatched(boot: u.bootStamp())
        }
        u.uptime = 5
        let afterUptimeReboot = u.host(20)
        check(try afterUptimeReboot.status().maintenance == .unresolved(restartObserved: true), "first reboot detected via uptime without prior UI observation")
        u.uptime = 5000
        check(try afterUptimeReboot.status().maintenance == .unresolved(restartObserved: true), "sticky restart survives uptime advancing")
        try afterUptimeReboot.clearMaintenanceAfterRestart()
        check(try u.fence.snapshot().maintenance == nil, "cleared after sticky first-reboot recovery")

        // 3. Same boot (equal bootID) wins even with lower uptime and a tampered sidecar claiming restarted == true.
        let same = World()
        same.bootID = bootA
        same.uptime = 1000
        _ = same.host(10).denial("warmup")
        let sameToken: String
        do {
            let lease = try same.fence.beginMaintenance()
            sameToken = lease.identifier
            try lease.markDispatched(boot: same.bootStamp())
        }
        let tampered = "{\"schema\":1,\"token\":\"\(sameToken)\",\"boot\":{\"bootID\":\"\(bootA)\",\"uptime\":1000},\"restarted\":true}"
        try Data(tampered.utf8).write(to: same.root.appendingPathComponent("ContinuumMaintenanceSeen-v1.json"), options: .atomic)
        same.uptime = 5
        check(try same.host(20).status().maintenance == .unresolved(restartObserved: false), "same bootID beats lower uptime and tampered sidecar")
        do {
            try same.host(20).clearMaintenanceAfterRestart()
            check(false, "same boot must not clear")
        } catch {}

        // 4. Same boot (nil bootID, higher uptime) remains blocked.
        let sameNil = World()
        sameNil.bootID = nil
        sameNil.uptime = 1000
        _ = sameNil.host(10).denial("warmup")
        do {
            let lease = try sameNil.fence.beginMaintenance()
            try lease.markDispatched(boot: sameNil.bootStamp())
        }
        sameNil.uptime = 9000
        check(try sameNil.host(20).status().maintenance == .unresolved(restartObserved: false), "same boot nil bootID stays pending")

        // 5. Mismatched bootID availability stays inconclusive.
        let mismatch = World()
        mismatch.bootID = bootA
        mismatch.uptime = 1000
        _ = mismatch.host(10).denial("warmup")
        do {
            let lease = try mismatch.fence.beginMaintenance()
            try lease.markDispatched(boot: mismatch.bootStamp())
        }
        mismatch.bootID = nil
        mismatch.uptime = 5
        check(try mismatch.host(20).status().maintenance == .unresolved(restartObserved: false), "bootID -> nil stays inconclusive")

        // 6. Legacy marker without maintenanceBoot stays fail-closed on first sight even after reboot.
        let legacy = World()
        legacy.bootID = bootB
        legacy.uptime = 5
        _ = legacy.host(10).denial("warmup")
        let legacyToken = UUID().uuidString
        let legacyJSON = "{\"schema\":1,\"guests\":{},\"maintenance\":\"\(legacyToken)\",\"maintenanceStage\":\"dispatched\"}"
        try Data(legacyJSON.utf8).write(to: legacy.root.appendingPathComponent("ContinuumFence-v1.json"), options: .atomic)
        check(try legacy.host(20).status().maintenance == .unresolved(restartObserved: false), "legacy marker fails closed without prior observation")

        // 7. Corrupt / symlinked sidecar is never overwritten; valid dispatch boot stamp still governs.
        let sym = World()
        sym.bootID = bootA
        sym.uptime = 1000
        _ = sym.host(10).denial("warmup")
        do {
            let lease = try sym.fence.beginMaintenance()
            try lease.markDispatched(boot: sym.bootStamp())
        }
        let seenURL = sym.root.appendingPathComponent("ContinuumMaintenanceSeen-v1.json")
        let decoy = sym.root.appendingPathComponent("decoy-seen.json")
        try Data("{corrupt".utf8).write(to: decoy)
        check(symlink(decoy.path, seenURL.path) == 0, "create sidecar symlink")
        check(try sym.host(20).status().maintenance == .unresolved(restartObserved: false), "same boot with symlinked sidecar stays pending")
        sym.bootID = bootB
        sym.uptime = 90_000
        check(try sym.host(20).status().maintenance == .unresolved(restartObserved: true), "authoritative dispatch boot stamp detects new boot")
        var st = stat()
        check(lstat(seenURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK, "symlinked sidecar is not overwritten")

        // 8. Corrupt maintenanceBoot inside fence state fails closed.
        let bad = World()
        _ = bad.host(10).denial("warmup")
        let badJSON = "{\"schema\":1,\"guests\":{},\"maintenance\":\"\(UUID().uuidString)\",\"maintenanceStage\":\"dispatched\",\"maintenanceBoot\":{\"bootID\":\"NOT-A-UUID\",\"uptime\":10}}"
        try Data(badJSON.utf8).write(to: bad.root.appendingPathComponent("ContinuumFence-v1.json"), options: .atomic)
        do {
            _ = try bad.host(20).status()
            check(false, "corrupt maintenanceBoot must fail closed")
        } catch {}
    }

    // A dispatch stamp decides alone. It never writes weaker evidence beside
    // itself, and proof never replaces evidence it does not understand.
    static func restartEvidencePreserved() throws {
        let bootA = "11111111-1111-1111-1111-111111111111"
        let bootB = "22222222-2222-2222-2222-222222222222"
        func pending() throws -> (World, URL, String) {
            let w = World(); w.bootID = bootA
            _ = w.host(10).denial("a")
            let lease = try w.fence.beginMaintenance()
            try lease.markDispatched(boot: w.bootStamp())
            return (w, w.root.appendingPathComponent("ContinuumMaintenanceSeen-v1.json"), lease.identifier)
        }
        let (w, seen, _) = try pending()
        for (id, uptime) in [(bootA, 5_000), (nil, 5_000), (nil, 5)] as [(String?, Double)] {
            w.bootID = id; w.uptime = uptime
            check(try w.host(20).status().maintenance == .unresolved(restartObserved: false), "inconclusive")
            check(!FileManager.default.fileExists(atPath: seen.path), "no weaker observation written")
        }
        for make in [
            { Data("{\"schema\":99,\"token\":\"\($0)\",\"boot\":{\"uptime\":1},\"restarted\":false}".utf8) },
            { _ in Data(repeating: 0x20, count: 1 << 20) },
            { _ in Data("{bad".utf8) },
        ] as [(String) -> Data] {
            let (w, seen, token) = try pending(), evidence = make(token)
            try evidence.write(to: seen)
            w.bootID = bootB; w.uptime = 5
            check(try w.host(20).status().maintenance == .unresolved(restartObserved: true), "stamp is enough")
            check(try Data(contentsOf: seen) == evidence, "unknown evidence preserved")
        }
    }

    static func pendingRecoveryAdmission() throws {
        let w = World(), host = w.host(10)
        let adapter = WarmLaunchAdmission(sideStoreAvailable: { true }, coordinatorDenial: { mode in
            switch mode {
            case .signingManager: return host.signingManagerDenial()
            case .signingManagerRecovery: return host.signingManagerRecoveryDenial()
            case .directLaunch: return host.directLaunchDenial()
            }
        })
        check(host.signingManagerRecoveryDenial() == nil, "idle")
        do {
            let lease = try w.fence.beginMaintenance()
            check(host.signingManagerRecoveryDenial() == .maintenance && host.denial("a") == .maintenance, "live reservation")
            try lease.markDispatched()
            check(host.signingManagerRecoveryDenial() == .maintenance, "live sender")
            check(adapter.failureMessage(for: .signingManagerRecovery)?.contains("still running") == true, "says what to wait for")
            withExtendedLifetime(lease) {}
        }
        check(host.signingManagerRecoveryDenial() == nil, "Renewal tab may open the store")
        check(host.signingManagerDenial() == .maintenance, "links and shared files may not")
        check(host.directLaunchDenial() == .maintenance && host.denial("a") == .maintenance, "apps still wait")
        let marker = try w.fence.snapshot()
        check(marker.maintenance != nil && marker.maintenanceStage == .dispatched && marker.maintenanceBoot != nil, "opening settles nothing")
        do { _ = try w.fence.beginMaintenance(); check(false, "store cannot write while pending") } catch {}
        // Owner evidence that is not a plain file proves nothing.
        let owner = w.root.appendingPathComponent("ContinuumFence-v1-owner-" + marker.maintenance! + ".lock")
        let target = w.root.appendingPathComponent("target")
        try Data().write(to: target)
        for replace in [
            {},
            { check(mkfifo(owner.path, 0o600) == 0, "fifo") },
            { try FileManager.default.createDirectory(at: owner, withIntermediateDirectories: false) },
            { check(symlink(target.path, owner.path) == 0, "symlink") },
        ] as [() throws -> Void] {
            try? FileManager.default.removeItem(at: owner)
            try replace()
            check(host.signingManagerRecoveryDenial() == .storage, "untrusted owner evidence fails closed")
            check(host.denial("a") == .maintenance, "still pending")
        }
        // A crash during an upload leaves an unsent reservation behind.
        for admit in [{ $0.denial("a") }, { $0.directLaunchDenial() }, { $0.signingManagerDenial() }] as [(WarmSessionCoordinator) -> WarmSessionCoordinator.Denial?] {
            let u = World(), later = u.host(10)
            _ = later.denial("a")
            do { let lease = try u.fence.beginMaintenance(); withExtendedLifetime(lease) {} }
            check(admit(later) == nil, "abandoned unsent work does not block")
            check(try later.status().maintenance == .recoveredBeforeDispatch, "but is still reported")
            check(try later.status().maintenance == .idle, "once")
        }
        // Brief contention from the store is waited out; damage is not renewal.
        let u = World(), later = u.host(10)
        _ = later.denial("a")
        do { let lease = try u.fence.beginMaintenance(); withExtendedLifetime(lease) {} }
        let fd = open(u.root.appendingPathComponent("ContinuumFence-v1.lock").path, O_RDWR)
        check(flock(fd, LOCK_EX | LOCK_NB) == 0, "store holds the state lock")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.012) { close(fd) }
        check(later.denial("a") == nil, "short contention retried")
        let bad = World(), reader = bad.host(10)
        _ = reader.denial("a")
        let token = try bad.fence.beginMaintenance().identifier
        try FileManager.default.removeItem(at: bad.root.appendingPathComponent("ContinuumFence-v1-owner-" + token + ".lock"))
        check(reader.denial("a") == .storage, "missing evidence is a storage failure")
        check(try bad.fence.snapshot().maintenance == token, "and nothing was cleared")
    }

    static func windowCloseAfterExit() throws {
        // Crashed/exited after starting with an active reservation: close must dismiss the window.
        check(
            WarmWindowClosePolicy.action(didDismiss: false, didExit: true, didStart: true, hasReservation: true) == .dismissNow,
            "close after exit callback dismisses terminated window"
        )
        // Repeat close after dismissal is ignored (idempotent).
        check(
            WarmWindowClosePolicy.action(didDismiss: true, didExit: true, didStart: true, hasReservation: true) == .ignore,
            "repeat close after dismissal is ignored"
        )
        // Still starting with a reservation and no exit callback yet: wait for exit.
        check(
            WarmWindowClosePolicy.action(didDismiss: false, didExit: false, didStart: false, hasReservation: true) == .waitForExit,
            "closing while starting with reservation waits for exit"
        )
        // Running with a reservation and no exit callback yet: wait for exit.
        check(
            WarmWindowClosePolicy.action(didDismiss: false, didExit: false, didStart: true, hasReservation: true) == .waitForExit,
            "closing while running waits for exit"
        )
        // Failed before acquiring a reservation: dismiss immediately.
        check(
            WarmWindowClosePolicy.action(didDismiss: false, didExit: false, didStart: false, hasReservation: false) == .dismissNow,
            "closing unstarted window without reservation dismisses immediately"
        )
        // Post-exit window dismissal must not release an unconfirmed guest reservation.
        let w = World()
        let host = w.host(10)
        let token = try host.reserve("a")
        check(host.markRequested("a", token: token), "requested")
        host.markUnknown("a", token: token)
        check(
            WarmWindowClosePolicy.action(didDismiss: false, didExit: true, didStart: true, hasReservation: true) == .dismissNow,
            "window can close after exit callback"
        )
        check(try w.guests()["a"] == token, "window dismissal does not release uncertain reservation")
    }

    static func preparationAdmissionAndTweakKeys() throws {
        // Order 1: sibling container c1 is open -> mutating preparation for c2/shared bundle is refused.
        let w1 = World()
        let hostA1 = w1.host(10)
        let hostB1 = w1.host(20)
        let appAKeys = ContinuumPreparationPlan.keys(
            containers: ["c1", "c2"],
            bundlePath: "/Apps/Shared.app",
            appTweakPath: "/Tweaks/Shared",
            globalTweakPath: "/Tweaks",
            needs: .init(app: true, appTweaks: false, globalTweaks: false)
        )
        let resToken = try hostA1.reserve("c1")
        check(hostA1.markRequested("c1", token: resToken), "c1 requested")
        var deniedInUse = false
        do {
            _ = try hostB1.beginPreparing(appAKeys, onlyIfClosed: true)
        } catch let d as WarmSessionCoordinator.Denial {
            deniedInUse = (d == .inUse)
        }
        check(deniedInUse, "mutating preparation refused while sibling container c1 is open")
        hostA1.release("c1", token: resToken)

        // Order 2: preparation held -> read-only assertNotPreparing and sibling reserve are refused until endPreparing.
        let prepToken = try hostA1.beginPreparing(appAKeys, onlyIfClosed: true)
        var assertDenied = false
        do { try hostB1.assertNotPreparing(["c2"]) } catch let d as WarmSessionCoordinator.Denial { assertDenied = (d == .changing) }
        check(assertDenied, "assertNotPreparing refuses launch while another copy prepares app")
        var reserveDenied = false
        do { _ = try hostB1.reserve("c2") } catch let d as WarmSessionCoordinator.Denial { reserveDenied = (d == .changing) }
        check(reserveDenied, "sibling container reserve refused while app is preparing")
        check(hostA1.endPreparing(prepToken), "endPreparing succeeds")
        try hostB1.assertNotPreparing(["c2"])
        let c2Token = try hostB1.reserve("c2")
        hostB1.release("c2", token: c2Token)

        // Two different apps signing the same global tweak folder serialize via tweak:<path> key.
        let w2 = World()
        let h1 = w2.host(10)
        let h2 = w2.host(20)
        let aGlobal = ContinuumPreparationPlan.keys(
            containers: ["a1"], bundlePath: "/Apps/A.app",
            appTweakPath: "/Tweaks/A", globalTweakPath: "/Tweaks",
            needs: .init(app: false, appTweaks: false, globalTweaks: true)
        )
        let bGlobal = ContinuumPreparationPlan.keys(
            containers: ["b1"], bundlePath: "/Apps/B.app",
            appTweakPath: "/Tweaks/B", globalTweakPath: "/Tweaks",
            needs: .init(app: false, appTweaks: false, globalTweaks: true)
        )
        let bOwnOnly = ContinuumPreparationPlan.keys(
            containers: ["b1"], bundlePath: "/Apps/B.app",
            appTweakPath: "/Tweaks/B", globalTweakPath: "/Tweaks",
            needs: .init(app: false, appTweaks: true, globalTweaks: false)
        )
        let gTok = try h1.beginPreparing(aGlobal, onlyIfClosed: true)
        var globalConflict = false
        do { _ = try h2.beginPreparing(bGlobal, onlyIfClosed: true) } catch let d as WarmSessionCoordinator.Denial { globalConflict = (d == .changing) }
        check(globalConflict, "two apps cannot sign global tweaks simultaneously")
        let bOwnTok = try h2.beginPreparing(bOwnOnly, onlyIfClosed: true)
        check(h2.endPreparing(bOwnTok), "app B signs its own unrelated tweak folder cleanly")
        check(h1.endPreparing(gTok), "global tweak preparation ended")

        // Post-claim re-check helper detects newly needed tweak folder outside claimed keys.
        check(!ContinuumPreparationPlan.claimedCovers(
            claimed: .init(app: true, appTweaks: false, globalTweaks: false),
            current: .init(app: true, appTweaks: true, globalTweaks: false)
        ), "unclaimed app tweak folder rejected")
        check(ContinuumPreparationPlan.claimedCovers(
            claimed: .init(app: true, appTweaks: true, globalTweaks: true),
            current: .init(app: false, appTweaks: true, globalTweaks: false)
        ), "subset of claimed tweak folders allowed")
    }

    static func sharedTweakAdmission() throws {
        // Key matching boundaries: prefix, nested subtree, wildcard, opt-out, traversal.
        check(!ContinuumTweakKeys.conflicts("tweak-tree:/Tweaks/Foo", "tweak-tree:/Tweaks/FooBar"), "sibling prefix does not falsely conflict")
        check(ContinuumTweakKeys.conflicts("tweak-tree:/Tweaks/Foo", "tweak:/Tweaks/Foo/Sub"), "nested folder conflicts with subtree")
        check(ContinuumTweakKeys.conflicts("tweak:*", "tweak:/Tweaks/Global"), "wildcard conflicts with any tweak key")
        check(!ContinuumTweakKeys.conflicts("tweak:/Tweaks/Global", "container-a"), "tweak key never matches container key")
        check(ContinuumTweakKeys.guestKeys(tweakRoot: "/Tweaks", tweakFolder: "Shared", dontInjectTweakLoader: true).isEmpty, "opt-out guest loads no tweaks")
        check(ContinuumTweakKeys.guestKeys(tweakRoot: "/Tweaks", tweakFolder: "../escape", dontInjectTweakLoader: false) == [ContinuumTweakKeys.any], "traversal fails closed")
        check(ContinuumTweakKeys.guestKeys(tweakRoot: nil, tweakFolder: "Shared", dontInjectTweakLoader: false) == [ContinuumTweakKeys.any], "missing tweak root fails closed")

        let appATweaks = ContinuumTweakKeys.guestKeys(tweakRoot: "/Tweaks", tweakFolder: "Shared", dontInjectTweakLoader: false)
        let appBTweaks = ContinuumTweakKeys.guestKeys(tweakRoot: "/Tweaks", tweakFolder: "Shared", dontInjectTweakLoader: false)
        let appOtherTweaks = ContinuumTweakKeys.guestKeys(tweakRoot: "/Tweaks", tweakFolder: "Other", dontInjectTweakLoader: false)
        let optOutTweaks = ContinuumTweakKeys.guestKeys(tweakRoot: "/Tweaks", tweakFolder: "Shared", dontInjectTweakLoader: true)

        // Order 1: App A open with Shared -> App B cannot sign/change Shared, can change Other.
        let w1 = World()
        let h1 = w1.host(10)
        let h2 = w1.host(20)
        let aTok = try h1.reserve("a1", tweakKeys: appATweaks)
        check(h1.markRequested("a1", token: aTok), "app A requested with shared tweaks")
        var prepDeniedInUse = false
        do { _ = try h2.beginPreparing(["tweak-tree:/Tweaks/Shared"], onlyIfClosed: true) }
        catch let d as WarmSessionCoordinator.Denial { prepDeniedInUse = (d == .inUse) }
        check(prepDeniedInUse, "writer refused on shared tweak folder while app A is open")
        var changeDeniedInUse = false
        do { try h2.changeApp(["tweak-tree:/Tweaks/Shared"]) { } }
        catch let d as WarmSessionCoordinator.Denial { changeDeniedInUse = (d == .inUse) }
        check(changeDeniedInUse, "management change refused on shared tweak folder while app A is open")
        var globalDeniedInUse = false
        do { _ = try h2.beginPreparing(["tweak:/Tweaks/global"], onlyIfClosed: true) }
        catch let d as WarmSessionCoordinator.Denial { globalDeniedInUse = (d == .inUse) }
        check(globalDeniedInUse, "global tweak write refused while non-opt-out app A is open")
        let otherTok = try h2.beginPreparing(["tweak-tree:/Tweaks/Other"], onlyIfClosed: true)
        check(h2.endPreparing(otherTok), "unrelated Other folder allowed while app A is open")
        h1.release("a1", token: aTok)

        // Order 2: Writer claims Shared -> App B warm reserve and read-only check refused; Other & opt-out allowed.
        let wTok = try h1.beginPreparing(["tweak-tree:/Tweaks/Shared"], onlyIfClosed: true)
        var bReserveDenied = false
        do { _ = try h2.reserve("b1", tweakKeys: appBTweaks) }
        catch let d as WarmSessionCoordinator.Denial { bReserveDenied = (d == .changing) }
        check(bReserveDenied, "app B launch refused while Shared tweak folder is being written")
        var bReadOnlyDenied = false
        do { try h2.assertNotPreparing(["b1"] + appBTweaks) }
        catch let d as WarmSessionCoordinator.Denial { bReadOnlyDenied = (d == .changing) }
        check(bReadOnlyDenied, "read-only check refused while Shared tweak folder is being written")
        let oTok = try h2.reserve("other1", tweakKeys: appOtherTweaks)
        h2.release("other1", token: oTok)
        let optTok = try h2.reserve("opt1", tweakKeys: optOutTweaks)
        h2.release("opt1", token: optTok)
        check(h1.endPreparing(wTok), "shared tweak write finished")

        // Global write vs opt-out: opt-out app open does NOT block global write; global write blocks non-opt-out only.
        let optLive = try h1.reserve("opt2", tweakKeys: optOutTweaks)
        check(h1.markRequested("opt2", token: optLive), "opt-out app open")
        let gTok = try h2.beginPreparing(["tweak:/Tweaks/global"], onlyIfClosed: true)
        var nonOptDenied = false
        do { _ = try h1.reserve("a2", tweakKeys: appATweaks) }
        catch let d as WarmSessionCoordinator.Denial { nonOptDenied = (d == .changing) }
        check(nonOptDenied, "global write blocks non-opt-out app")
        let optLaunch2 = try h1.reserve("opt3", tweakKeys: optOutTweaks)
        h1.release("opt3", token: optLaunch2)
        check(h2.endPreparing(gTok), "global write allowed with only opt-out open")
        h1.release("opt2", token: optLive)

        // Legacy/unknown open record (tweakKeys == nil) conservatively blocks any tweak write.
        let wLegacy = World()
        let lh1 = wLegacy.host(10)
        let lh2 = wLegacy.host(20)
        let legacyTok = try lh1.reserve("legacy1", tweakKeys: nil)
        var legacyDenied = false
        do { _ = try lh2.beginPreparing(["tweak-tree:/Tweaks/Other"], onlyIfClosed: true) }
        catch let d as WarmSessionCoordinator.Denial { legacyDenied = (d == .inUse) }
        check(legacyDenied, "legacy record with unknown tweakKeys blocks tweak writes")
        lh1.release("legacy1", token: legacyTok)

        // Recovery: abandoned preparation from dead host clears and unblocks affected tweak launch.
        let wRec = World()
        let deadHost = wRec.host(10)
        let liveHost = wRec.host(20)
        _ = try deadHost.beginPreparing(["tweak:/Tweaks/global"], onlyIfClosed: true)
        wRec.lock.lock(); wRec.gone.insert(10); wRec.lock.unlock()
        let recTok = try liveHost.reserve("rec1", tweakKeys: appATweaks)
        liveHost.release("rec1", token: recTok)

        // Move between private and shared: open app B using Shared blocks app A's moveToAppGroup and movePrivateDoc.
        let wMove = World()
        let mh1 = wMove.host(10)
        let mh2 = wMove.host(20)
        let sharedBase = wMove.root.appendingPathComponent("sharedTweaks", isDirectory: true)
        let privBase = wMove.root.appendingPathComponent("privTweaks", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedBase, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: privBase, withIntermediateDirectories: true)
        let sharedFolderURL = sharedBase.appendingPathComponent("Shared", isDirectory: true)
        let privFolderURL = privBase.appendingPathComponent("Shared", isDirectory: true)
        let appBSharedKeys = ContinuumTweakKeys.guestKeys(tweakRoot: sharedBase.path, tweakFolder: "Shared", dontInjectTweakLoader: false)
        let bOpenTok = try mh1.reserve("appB", tweakKeys: appBSharedKeys)
        check(mh1.markRequested("appB", token: bOpenTok), "app B open using shared folder")

        let toSharedMoveKeys = ["appA"] + ContinuumTweakKeys.moveKeys(from: privFolderURL.path, to: sharedFolderURL.path)
        var moveToSharedDenied = false
        do { try mh2.changeApp(toSharedMoveKeys) { } }
        catch let d as WarmSessionCoordinator.Denial { moveToSharedDenied = (d == .inUse) }
        check(moveToSharedDenied, "moveToAppGroup refused while open app B uses destination shared tweak folder")

        let toPrivMoveKeys = ["appA"] + ContinuumTweakKeys.moveKeys(from: sharedFolderURL.path, to: privFolderURL.path)
        var moveToPrivDenied = false
        do { try mh2.changeApp(toPrivMoveKeys) { } }
        catch let d as WarmSessionCoordinator.Denial { moveToPrivDenied = (d == .inUse) }
        check(moveToPrivDenied, "movePrivateDoc refused while open app B uses source shared tweak folder")

        // Dangling folder cleanup skips global, global.disabled, TweakLoader.dylib, and known in-use folders.
        check(ContinuumTweakKeys.shouldSkipDanglingSharedTweakItem("global", inUse: []), "global skipped by dangling cleanup")
        check(ContinuumTweakKeys.shouldSkipDanglingSharedTweakItem("global.disabled", inUse: []), "global.disabled skipped by dangling cleanup")
        check(ContinuumTweakKeys.shouldSkipDanglingSharedTweakItem("TweakLoader.dylib", inUse: []), "TweakLoader.dylib skipped by dangling cleanup")
        check(ContinuumTweakKeys.shouldSkipDanglingSharedTweakItem("Shared", inUse: ["Shared"]), "in-use folder skipped")
        check(!ContinuumTweakKeys.shouldSkipDanglingSharedTweakItem("Dangling", inUse: ["Shared"]), "unused folder eligible")

        // Open shared app blocks moving its tweak folder and moving global, while allowing genuinely dangling folder.
        var danglingInUseDenied = false
        do { try mh2.changeApp(ContinuumTweakKeys.moveKeys(from: sharedFolderURL.path, to: privFolderURL.path)) { } }
        catch let d as WarmSessionCoordinator.Denial { danglingInUseDenied = (d == .inUse) }
        check(danglingInUseDenied, "dangling cleanup cannot move folder used by open shared app")
        var danglingGlobalDenied = false
        let globalSrc = sharedBase.appendingPathComponent("global").path
        let globalDst = privBase.appendingPathComponent("global").path
        do { try mh2.changeApp(ContinuumTweakKeys.moveKeys(from: globalSrc, to: globalDst)) { } }
        catch let d as WarmSessionCoordinator.Denial { danglingGlobalDenied = (d == .inUse) }
        check(danglingGlobalDenied, "dangling cleanup cannot move global while shared app is open")
        let danglingSrc = sharedBase.appendingPathComponent("Dangling").path
        let danglingDst = privBase.appendingPathComponent("Dangling").path
        var danglingAllowed = false
        try mh2.changeApp(ContinuumTweakKeys.moveKeys(from: danglingSrc, to: danglingDst)) { danglingAllowed = true }
        check(danglingAllowed, "unused dangling folder can move when no open app uses it")
        mh1.release("appB", token: bOpenTok)

        // Once app B closes, moving Shared between shared and private succeeds.
        var moveAllowedAfterClose = false
        try mh2.changeApp(toPrivMoveKeys) { moveAllowedAfterClose = true }
        check(moveAllowedAfterClose, "movePrivateDoc succeeds after app B closes")

        // Nonexistent destination path resolves symlinks on deepest existing ancestor
        // and stays identical before and after creation (avoiding Apple URL /private drift).
        let linkParent = wMove.root.appendingPathComponent("sharedLink", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkParent, withDestinationURL: sharedBase)
        let missingViaLink = linkParent.appendingPathComponent("CreatedLater", isDirectory: true)
        let missingViaReal = sharedBase.appendingPathComponent("CreatedLater", isDirectory: true)
        let beforeViaLink = ContinuumTweakKeys.normalizePath(missingViaLink.path)
        let beforeViaReal = ContinuumTweakKeys.normalizePath(missingViaReal.path)
        check(beforeViaLink == beforeViaReal, "nonexistent path normalizes symlinked ancestor identically")
        try FileManager.default.createDirectory(at: missingViaReal, withIntermediateDirectories: true)
        let afterViaLink = ContinuumTweakKeys.normalizePath(missingViaLink.path)
        let afterViaReal = ContinuumTweakKeys.normalizePath(missingViaReal.path)
        check(beforeViaLink == afterViaLink && afterViaLink == afterViaReal, "normalized key matches before and after folder creation")

        // Creating/changing a missing `global` folder is refused while an app with tweaks is open.
        let missingGlobalBase = wMove.root.appendingPathComponent("noGlobalYet", isDirectory: true)
        try FileManager.default.createDirectory(at: missingGlobalBase, withIntermediateDirectories: true)
        let missingGlobalKeys = ContinuumTweakKeys.guestKeys(tweakRoot: missingGlobalBase.path, tweakFolder: nil, dontInjectTweakLoader: false)
        let gAppTok = try mh1.reserve("globalApp", tweakKeys: missingGlobalKeys)
        check(mh1.markRequested("globalApp", token: gAppTok), "app open before global exists")
        let missingGlobalPath = missingGlobalBase.appendingPathComponent("global").path
        var missingGlobalDenied = false
        do { try mh2.changeApp(["tweak:" + ContinuumTweakKeys.normalizePath(missingGlobalPath)]) { } }
        catch let d as WarmSessionCoordinator.Denial { missingGlobalDenied = (d == .inUse) }
        check(missingGlobalDenied, "changing missing global folder refused while app with tweaks is open")
        mh1.release("globalApp", token: gAppTok)

        // Symlinked global alias (live or dangling) and symlinked tweakFolder fail closed to tweak:*.
        let symRoot = wMove.root.appendingPathComponent("symGlobalRoot", isDirectory: true)
        let symTarget = wMove.root.appendingPathComponent("symTarget", isDirectory: true)
        try FileManager.default.createDirectory(at: symRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: symTarget, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symRoot.appendingPathComponent("global"), withDestinationURL: symTarget)
        check(ContinuumTweakKeys.guestKeys(tweakRoot: symRoot.path, tweakFolder: nil, dontInjectTweakLoader: false) == [ContinuumTweakKeys.any], "symlinked global alias fails closed")
        try FileManager.default.removeItem(at: symRoot.appendingPathComponent("global"))
        try FileManager.default.createSymbolicLink(at: symRoot.appendingPathComponent("global"), withDestinationURL: wMove.root.appendingPathComponent("doesNotExist"))
        check(ContinuumTweakKeys.guestKeys(tweakRoot: symRoot.path, tweakFolder: nil, dontInjectTweakLoader: false) == [ContinuumTweakKeys.any], "dangling global symlink fails closed")
        try FileManager.default.removeItem(at: symRoot.appendingPathComponent("global"))
        try FileManager.default.createSymbolicLink(at: symRoot.appendingPathComponent("AppLink"), withDestinationURL: symTarget)
        check(ContinuumTweakKeys.guestKeys(tweakRoot: symRoot.path, tweakFolder: "AppLink", dontInjectTweakLoader: false) == [ContinuumTweakKeys.any], "symlinked tweakFolder fails closed")
        check(ContinuumTweakKeys.guestKeys(tweakRoot: symRoot.path, tweakFolder: "AppLink/nested", dontInjectTweakLoader: false) == [ContinuumTweakKeys.any], "nested symlink segment fails closed")

        // Dangling cleanup excludes generated .continuum-stage-<UUID>.disabled dirs, not unrelated user folders.
        let stageDir = ".continuum-stage-12345678-1234-1234-1234-1234567890AB.disabled"
        check(ContinuumTweakKeys.shouldSkipDanglingSharedTweakItem(stageDir, inUse: []), "generated staging dir excluded from dangling moves")
        check(!ContinuumTweakKeys.shouldSkipDanglingSharedTweakItem(".continuum-stage-my-notes", inUse: []), "unrelated prefixed folder not treated as staging")
        check(!ContinuumTweakKeys.shouldSkipDanglingSharedTweakItem(".continuum-stage-stale.disabled", inUse: []), "non-UUID .disabled folder not treated as staging")
    }
}
