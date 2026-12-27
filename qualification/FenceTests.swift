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
            try rejects("double dispatch rejected") { try lease.markDispatched() }
            try lease.finish()
            try require(try fence.snapshot().maintenance == nil, "normal completion clears")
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
