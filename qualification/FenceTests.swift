import Foundation
import Darwin

@main
struct FenceTests {
    enum Failure: Error { case assertion(String) }
    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure.assertion(message) }
    }
    static func rejects(_ message: String, _ body: () throws -> Void) throws {
        do { try body() } catch { return }
        throw Failure.assertion(message)
    }
    static func main() throws {
        let args = CommandLine.arguments
        let root = URL(fileURLWithPath: args[2], isDirectory: true)
        let fence = ContinuumFence(root: root)
        switch args[1] {
        case "beforeHost":
            try rejects("store must not bootstrap") { _ = try fence.beginMaintenance() }
        case "host":
            try fence.initializeHost()
            let s = try fence.snapshot()
            try require(s.guests.isEmpty && s.maintenance == nil, "fresh host")
        case "guest":
            try fence.reserveGuest("guest", token: UUID().uuidString)
        case "blockMaintenance":
            try rejects("guest marker survives process exit") { _ = try fence.beginMaintenance() }
            try rejects("wrong guest token") { try fence.releaseGuest("guest", token: UUID().uuidString) }
        case "release":
            guard let token = try fence.snapshot().guests["guest"] else { throw Failure.assertion("guest absent") }
            try fence.releaseGuest("guest", token: token)
        case "holdReserved", "holdDispatched":
            let lease = try fence.beginMaintenance()
            defer { withExtendedLifetime(lease) {} }
            if args[1] == "holdDispatched" { try lease.markDispatched() }
            print("READY"); fflush(stdout)
            Thread.sleep(forTimeInterval: 120)
        case "active":
            try require(try fence.recoverAbandonedReservation() == .activeOrBusy, "live owner must not be unlocked")
            try rejects("active owner blocks guest") { try fence.reserveGuest("new", token: UUID().uuidString) }
        case "recover":
            try require(try fence.recoverAbandonedReservation() == .recoveredBeforeDispatch, "abandoned unsent lease cleared")
            try require(try fence.snapshot().maintenance == nil, "cleared")
        case "unknown":
            try require(try fence.recoverAbandonedReservation() == .needsTerminalEvidence, "dispatched or legacy marker retained")
            try rejects("unknown blocks guest") { try fence.reserveGuest("new", token: UUID().uuidString) }
            try rejects("unknown blocks second writer") { _ = try fence.beginMaintenance() }
        case "normal":
            let lease = try fence.beginMaintenance()
            defer { withExtendedLifetime(lease) {} }
            try require(try fence.recoverAbandonedReservation() == .activeOrBusy, "same process live lease not recovered")
            try rejects("cannot finish before dispatch") { try lease.finish() }
            try lease.markDispatched()
            let dispatched = try fence.snapshot()
            try require(dispatched.maintenanceStage == .dispatched && dispatched.maintenanceBoot?.isValid == true, "dispatch records valid boot stamp")
            try rejects("double dispatch rejected") { try lease.markDispatched() }
            try lease.finish()
            let cleared = try fence.snapshot()
            try require(cleared.maintenance == nil && cleared.maintenanceStage == nil && cleared.maintenanceBoot == nil, "normal completion clears boot stamp")
        case "invalidBootStamp":
            let lease = try fence.beginMaintenance()
            defer { withExtendedLifetime(lease) {} }
            try rejects("negative uptime rejected") { try lease.markDispatched(boot: .init(bootID: nil, uptime: -1)) }
            try rejects("NaN uptime rejected") { try lease.markDispatched(boot: .init(bootID: nil, uptime: .nan)) }
            try rejects("infinite uptime rejected") { try lease.markDispatched(boot: .init(bootID: nil, uptime: .infinity)) }
            try rejects("non-UUID bootID rejected") { try lease.markDispatched(boot: .init(bootID: "not-a-uuid", uptime: 10)) }
            let stillReserved = try fence.snapshot()
            try require(stillReserved.maintenanceStage == .reserved && stillReserved.maintenanceBoot == nil, "failed dispatch keeps reserved state")
        case "corruptBootStamp":
            let token = UUID().uuidString
            let stateURL = root.appendingPathComponent("ContinuumFence-v1.json")
            for json in [
                "{\"schema\":1,\"guests\":{},\"maintenance\":null,\"maintenanceBoot\":{\"uptime\":10}}",
                "{\"schema\":1,\"guests\":{},\"maintenance\":\"\(token)\",\"maintenanceStage\":\"reserved\",\"maintenanceBoot\":{\"uptime\":10}}",
                "{\"schema\":1,\"guests\":{},\"maintenance\":\"\(token)\",\"maintenanceStage\":\"dispatched\",\"maintenanceBoot\":{\"uptime\":-5}}",
                "{\"schema\":1,\"guests\":{},\"maintenance\":\"\(token)\",\"maintenanceStage\":\"dispatched\",\"maintenanceBoot\":{\"bootID\":\"BAD\",\"uptime\":10}}"
            ] {
                try Data(json.utf8).write(to: stateURL, options: .atomic)
                try rejects("corrupt boot stamp rejected") { _ = try fence.snapshot() }
            }
        case "completeClearsBoot":
            let token = try fence.snapshot().maintenance!
            try fence.completeAfterVerifiedOutcome(token)
            let cleared = try fence.snapshot()
            try require(cleared.maintenance == nil && cleared.maintenanceStage == nil && cleared.maintenanceBoot == nil, "verified completion clears boot stamp")
        case "symlinkState":
            let stateURL = root.appendingPathComponent("ContinuumFence-v1.json")
            let target = root.appendingPathComponent("state-target.json")
            try FileManager.default.moveItem(at: stateURL, to: target)
            try require(symlink(target.path, stateURL.path) == 0, "create state symlink")
            try rejects("symlinked state rejected") { _ = try fence.snapshot() }
        case "oversizedState":
            let stateURL = root.appendingPathComponent("ContinuumFence-v1.json")
            try Data(repeating: 0x20, count: 16_385).write(to: stateURL)
            try rejects("oversized state rejected") { _ = try fence.snapshot() }
        case "raceGuest":
            do { try fence.reserveGuest("race", token: UUID().uuidString); print("ADMITTED") }
            catch { print("REJECTED") }
        case "raceMaintenance":
            do { let lease = try fence.beginMaintenance(); try lease.markDispatched(); print("ADMITTED") }
            catch { print("REJECTED") }
        case "inspectRace":
            let state = try fence.snapshot()
            try require((state.guests.count == 1 && state.maintenance == nil) ||
                        (state.guests.isEmpty && state.maintenance != nil), "mutually exclusive race result")
        case "missingState":
            try FileManager.default.removeItem(at: root.appendingPathComponent("ContinuumFence-v1.json"))
            try rejects("cannot recreate missing state") { try fence.initializeHost() }
            try rejects("no write without state") { _ = try fence.beginMaintenance() }
        case "missingOwner":
            guard let token = try fence.snapshot().maintenance else { throw Failure.assertion("missing test marker") }
            try FileManager.default.removeItem(at: root.appendingPathComponent("ContinuumFence-v1-owner-" + token + ".lock"))
            try rejects("owner missing is not proof") { _ = try fence.recoverAbandonedReservation() }
            try require(try fence.snapshot().maintenance == token, "marker preserved")
        case "legacyFixture":
            let json = "{\"schema\":1,\"guests\":{},\"maintenance\":\"\(UUID().uuidString)\"}"
            try Data(json.utf8).write(to: root.appendingPathComponent("ContinuumFence-v1.json"), options: .atomic)
        default:
            throw Failure.assertion("unknown scenario")
        }
    }
}
