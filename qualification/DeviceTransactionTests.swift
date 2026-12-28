import Foundation
import Dispatch

@main
struct DeviceTransactionTests {
    enum Failure: Error { case assertion(String) }
    struct Local: Error {}
    struct Device: Error {}
    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure.assertion(message) }
    }
    static func outcome(_ body: () async throws -> Void) async -> Error? {
        do { try await body(); return nil } catch { return error }
    }
    final class Log: @unchecked Sendable {
        private let lock = NSLock(); private var items: [String] = []
        func add(_ s: String) { lock.withLock { items.append(s) } }
        var all: [String] { lock.withLock { items } }
    }

    static func main() async throws {
        let mode = CommandLine.arguments[1]
        let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let fence = ContinuumFence(root: root)
        let gate = ContinuumDeviceGate()
        func clear() throws -> Bool { try fence.snapshot().maintenance == nil }

        switch mode {
        case "settle":
            try fence.initializeHost()
            // Local failure before anything is sent: released, original error kept.
            var error = await outcome { try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { _ in throw Local() } }
            try require(error is Local, "local error unchanged"); try require(try clear(), "unsent work released")
            // Unsent success.
            try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { _ in
                try require(try fence.snapshot().maintenanceStage == .reserved, "local preparation is reserved only")
            }
            try require(try clear(), "local preparation released")
            // Success.
            try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { t in
                try t.dispatch()
                try require(try fence.snapshot().maintenanceStage == .dispatched, "marked before the request")
                t.confirm()
            }
            try require(try clear(), "confirmed success released")
            // An unrelated error after device and metadata commit.
            error = await outcome { try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { t in
                try t.dispatch(); t.confirm(); throw Local()
            } }
            try require(error is Local, "post-commit error unchanged"); try require(try clear(), "confirmed work released")
            // Upload and install hold one reservation; only the install is sent.
            try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { t in
                let uploading = try fence.snapshot(), folder = t.stagingName
                try require(uploading.maintenance == t.identifier && uploading.maintenanceStage == .reserved, "reserved while uploading")
                do { try fence.reserveGuest("g", token: UUID().uuidString); throw Failure.assertion("guest during upload") }
                catch is ContinuumFence.FenceError {}
                try t.dispatch()
                try require(try fence.snapshot().maintenance == uploading.maintenance && t.stagingName == folder, "same token and folder")
                t.confirm()
            }
            try require(try clear(), "compound operation released")
            // Cancelled before dispatch.
            let task = Task { () -> Error? in
                await outcome { try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { t in
                    withUnsafeCurrentTask { $0?.cancel() }
                    try t.dispatch()
                } }
            }
            try require(await task.value is CancellationError, "cancelled before sending"); try require(try clear(), "cancel released")
        case "batch":
            // The second app fails after the first was confirmed.
            let error = await outcome { try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { t in
                try t.dispatch(); t.confirm()
                try t.dispatch()
                throw Device()
            } }
            try require(error is ContinuumUnresolvedWrite, "second request unresolved")
            try require(try fence.snapshot().maintenanceStage == .dispatched, "still blocked")
            let next = await outcome { try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { _ in } }
            try require(next is ContinuumFence.FenceError, "no later write starts")
        case "uploadRetry":
            // The device's staging area. A write may land after its upload failed.
            var device: [String: [String]] = [:]
            var folders: [String] = [], installed: [String] = []
            func attempt(_ content: String, failing: Error?) async -> Error? {
                await outcome { try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { t in
                    folders.append(t.stagingName)
                    device[t.stagingName, default: []].append(content)
                    if let failing { throw failing }
                    if let stale = folders.dropLast().last { device[stale, default: []].append("late") }
                    try t.dispatch()
                    installed = device[t.stagingName] ?? []
                    t.confirm()
                } }
            }
            for failure in [Device(), CancellationError()] as [Error] {
                let error = await attempt("old", failing: failure)
                try require(!(error is ContinuumUnresolvedWrite) && error != nil, "a failed upload is an ordinary failure")
                try require(try clear(), "a failed upload releases its reservation")
            }
            try require(await attempt("new", failing: nil) == nil, "retry succeeds at once")
            try require(installed == ["new"], "retry installs only its own upload")
            try require(Set(folders).count == 3 && folders.allSatisfy { !$0.contains("/") && !$0.contains("..") }, "one plain folder per attempt")
            // The install was sent: from here a failure is unknown again.
            let error = await outcome { try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { t in
                try t.dispatch(); throw Device()
            } }
            try require(error is ContinuumUnresolvedWrite, "failed install stays unresolved")
            try require(try fence.snapshot().maintenanceStage == .dispatched, "failed install still blocks")
        case "holdUpload":
            try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { t in
                _ = t.stagingName
                print("READY"); fflush(stdout)
                try await Task.sleep(nanoseconds: 120_000_000_000)
            }
        case "recoverUpload":
            try require(try fence.pendingOwnerHasExited(), "uploader exited")
            try require(try fence.recoverAbandonedReservation() == .recoveredBeforeDispatch, "a crash while uploading needs no outside evidence")
            try require(try clear(), "released")
        case "explicit", "cancelledAfter", "metadataFailure":
            let error = await outcome { try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { t in
                try t.dispatch()
                if mode == "explicit" { throw Device() }
                if mode == "metadataFailure" { throw Local() }
                throw CancellationError()
            } }
            try require(error is ContinuumUnresolvedWrite, "an error after sending proves nothing")
            try require(try fence.snapshot().maintenanceStage == .dispatched, "reservation kept")
        case "unconfirmed":
            let error = await outcome { try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { try $0.dispatch() } }
            try require(error is ContinuumUnresolvedWrite || error is ContinuumFence.FenceError, "missing confirmation is not success")
            try require(try fence.snapshot().maintenanceStage == .dispatched, "reservation kept")
        case "replace":
            var token = ""
            let error = await outcome { try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { t in
                token = t.identifier; try t.dispatch(); t.awaitReplacement()
            } }
            try require(error is ContinuumUnresolvedWrite, "self-replacement without readback must not report success")
            try require(try fence.snapshot().maintenance == token, "self-replacement stays pending")
        case "holdReplacement":
            try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { t in
                try t.dispatch(); t.awaitReplacement()
                print("READY"); fflush(stdout)
                try await Task.sleep(nanoseconds: 120_000_000_000)
            }
        case "completeRefused":
            guard let token = try fence.snapshot().maintenance else { throw Failure.assertion("no marker") }
            try require(try !fence.pendingOwnerHasExited(), "sender still running")
            for candidate in [token, UUID().uuidString, "../x"] {
                do { try fence.completeAfterVerifiedOutcome(candidate) {
                    fatalError("must not run commit on live/wrong token")
                } } catch { continue }
                throw Failure.assertion("live owner or wrong token accepted")
            }
            try require(try fence.snapshot().maintenance == token, "marker kept")
        case "completeAfterExit":
            guard let token = try fence.snapshot().maintenance else { throw Failure.assertion("no marker") }
            try require(try fence.pendingOwnerHasExited(), "sender exited")
            try require(try fence.snapshot().maintenanceStage == .dispatched, "knowing that settles nothing")
            do { try fence.completeAfterVerifiedOutcome(UUID().uuidString); throw Failure.assertion("wrong token") }
            catch is ContinuumFence.FenceError {}
            do {
                try fence.completeAfterVerifiedOutcome(token) { throw Local() }
                throw Failure.assertion("failed recovery commit accepted")
            } catch is Local {}
            try require(try fence.snapshot().maintenance == token, "failed recovery keeps token")
            var committed = false
            try fence.completeAfterVerifiedOutcome(token) { committed = true }
            try require(committed, "recovery commit ran")
            try require(try clear(), "exact token completed")
        case "completeUnsent":
            // Evidence about a request cannot settle one that was never sent.
            let token = try fence.beginMaintenance().identifier
            do { try fence.completeAfterVerifiedOutcome(token); throw Failure.assertion("reserved marker completed") }
            catch is ContinuumFence.FenceError {}
            try require(try fence.recoverAbandonedReservation() == .recoveredBeforeDispatch, "recovered as unsent")
        case "contention":
            // Another process holds the state lock briefly at each transition.
            let lockPath = root.appendingPathComponent("ContinuumFence-v1.lock").path
            func contend() -> DispatchSemaphore {
                let held = DispatchSemaphore(value: 0)
                Thread.detachNewThread {
                    let fd = open(lockPath, O_RDWR); flock(fd, LOCK_EX); held.signal()
                    usleep(50_000); flock(fd, LOCK_UN); close(fd)
                }
                return held
            }
            func wait(_ s: DispatchSemaphore) { s.wait() }
            for finish in [true, false] {
                let lease = try fence.beginMaintenance()
                if finish {
                    wait(contend()); try lease.markDispatched()
                    wait(contend()); try lease.finish()
                } else {
                    wait(contend()); try lease.cancel()
                }
                try require(try clear(), "brief contention does not strand a reservation")
            }
            let fd = open(lockPath, O_RDWR); flock(fd, LOCK_EX)
            let lease = Result { try fence.beginMaintenance() }
            flock(fd, LOCK_UN); close(fd)
            if case .success = lease { throw Failure.assertion("new reservations fail at once") }
        case "gate":
            let log = Log()
            try await withThrowingTaskGroup(of: Void.self) { group in
                for i in 0..<8 {
                    group.addTask {
                        try await ContinuumDeviceTransaction.perform(in: fence, gate: gate) { t in
                            log.add("in"); try t.dispatch()
                            try await Task.sleep(nanoseconds: UInt64(1 + i % 3) * 2_000_000)
                            t.confirm(); log.add("out")
                        }
                    }
                }
                try await group.waitForAll()
            }
            try require(log.all == Array(repeating: ["in", "out"], count: 8).flatMap { $0 }, "one writer at a time")
            // A cancelled waiter leaves the queue without blocking the next one.
            try await gate.enter()
            let waiter = Task { try await gate.enter() }
            let after = Task { try await gate.enter() }
            try await Task.sleep(nanoseconds: 20_000_000)
            waiter.cancel()
            let cancelled = await outcome { try await waiter.value }
            try require(cancelled is CancellationError, "waiter cancelled")
            gate.leave(); try await after.value; gate.leave()
            try await gate.enter(); gate.leave()
        case "evidence":
            let staged = Date(timeIntervalSince1970: 1_000), old = UUID().uuidString, new = UUID().uuidString
            let record = ContinuumSelfReplacement(token: UUID().uuidString, bundleID: "a.b", profileID: new, previousPath: "/old", stagedAt: staged)
            let data = try JSONSerialization.data(withJSONObject: ["name": "x", ContinuumSelfReplacement.key: record.json])
            let draft = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            try require(ContinuumSelfReplacement(draft: draft) == record, "round trip")
            try require(ContinuumSelfReplacement(draft: ["lastBundlePath": "/old"]) == nil, "legacy draft carries no evidence")
            for field in ["token", "bundleID", "profileID", "previousPath", "stagedAt"] {
                var broken = record.json; broken[field] = ""
                try require(ContinuumSelfReplacement(draft: [ContinuumSelfReplacement.key: broken]) == nil, "invalid \(field)")
            }
            func verdict(_ path: String, _ id: String?, _ profile: String?, _ refreshed: Date?) -> ContinuumSelfReplacement.Verdict {
                record.verdict(runningPath: path, runningBundleID: id, runningProfileID: profile, recordedRefresh: refreshed)
            }
            try require(verdict("/old", "a.b", new, nil) == .notReplaced, "same path")
            try require(verdict("/new", "a.b", old, nil) == .unverified, "changed path alone is not proof")
            try require(verdict("/new", "a.b", nil, nil) == .unverified, "unreadable profile")
            try require(verdict("/new", "a.c", new, nil) == .unverified, "other app")
            try require(verdict("/new", "a.b", new.lowercased(), staged) == .confirmed(applyDraft: true), "matching copy")
            try require(verdict("/new", "a.b", new, staged.addingTimeInterval(1)) == .confirmed(applyDraft: false), "newer database kept")
        case "journal":
            let journal = ContinuumRefreshJournal(directory: root.appendingPathComponent("journal"))
            let target = ContinuumRefreshJournal.Target(originalID: "a", installedID: "a.s", previousExpiry: Date(timeIntervalSince1970: 1))
            let reporter = ContinuumRefreshJournal.Reporter()
            try require(reporter.complete { _ in .reportedSuccess }, "nothing begun, nothing to report")
            try reporter.begin([target], in: journal)
            try require(reporter.complete { _ in .reportedSuccess }, "recorded")
            try require(reporter.complete { _ in .reportedFailure }, "second report ignored")
            var scan = try journal.scan()
            try require(scan.unfinished == 0 && scan.reportedUnverified == 1, "one report")
            try reporter.begin([target], in: journal)
            for file in try FileManager.default.contentsOfDirectory(at: journal.directory, includingPropertiesForKeys: nil) {
                try FileManager.default.removeItem(at: file)
            }
            try require(!reporter.complete { _ in .reportedSuccess }, "a lost record is reported, not thrown")
            let blocked = root.appendingPathComponent("file"); try Data().write(to: blocked)
            do { try reporter.begin([target], in: ContinuumRefreshJournal(directory: blocked)); throw Failure.assertion("must not start") }
            catch let error as Failure { throw error } catch {}
            scan = try journal.scan()
            try require(scan.unfinished == 0, "clean")
        default: throw Failure.assertion("unknown scenario")
        }
    }
}
