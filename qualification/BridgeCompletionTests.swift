import Foundation

@main
struct BridgeCompletionTests {
    static func require(_ condition: Bool, _ message: String) {
        if !condition { fatalError("FAIL: " + message) }
    }

    static func main() async throws {
        let early = BridgeCompletion()
        require(early.resolve(.success(())), "early completion")
        require(!early.resolve(.failure(bridgeError("late"))), "duplicate ignored")
        try await early.wait()
        do {
            try await early.wait()
            fatalError("second waiter accepted")
        } catch {}
        print("PASS: early reply, duplicate reply, and duplicate waiter")

        let failure = BridgeCompletion()
        require(failure.resolve(.failure(bridgeError("expected failure"))), "first error")
        require(!failure.resolve(.success(())), "late success ignored")
        do {
            try await failure.wait()
            fatalError("failure replaced")
        } catch {
            require(error.localizedDescription == "expected failure", "first failure preserved")
        }
        print("PASS: failure retained")

        for _ in 0..<100 {
            let signal = BridgeCompletion()
            async let awaiting: Void = signal.wait()
            let winners = await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<12 {
                    group.addTask { signal.resolve(.success(())) }
                }
                var total = 0
                for await value in group { if value { total += 1 } }
                return total
            }
            try await awaiting
            require(winners == 1, "exactly one winning resolution")
        }
        print("PASS: 100 concurrent callback races")

        let old = BridgeCompletion()
        let current = BridgeCompletion()
        old.resolve(.failure(bridgeError("stale operation")))
        require(!current.isResolved, "old result does not settle newer operation")
        current.resolve(.success(()))
        try await current.wait()
        print("PASS: per-operation completion isolation")

        let admission = BridgeAdmission()
        let accepted = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<32 { group.addTask { admission.acquire() } }
            var total = 0
            for await value in group { if value { total += 1 } }
            return total
        }
        require(accepted == 1, "single in-flight admission")
        admission.release(ambiguous: false)
        require(admission.acquire(), "normal terminal release")
        admission.release(ambiguous: true)
        require(!admission.acquire(), "ambiguous outcome latches admission")
        admission.release(ambiguous: false)
        require(!admission.acquire(), "duplicate release cannot clear latch")
        print("PASS: concurrency, terminal release, ambiguous latch")
    }
}
