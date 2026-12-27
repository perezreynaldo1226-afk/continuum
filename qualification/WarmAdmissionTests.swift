import Foundation

@main
struct WarmAdmissionTests {
    static func main() {
        let a = WarmAdmission()
        precondition(a.reserve("") == nil)
        let one = a.reserve("one")!
        let two = a.reserve("two")!
        let three = a.reserve("three")!
        precondition(a.count() == 3)
        precondition(a.reserve("four") == nil)
        precondition(a.reserve("one") == nil)
        precondition(a.markRunning("one", token: one))
        a.markUnknown("one", token: one)
        precondition(!a.markRunning("one", token: one))
        precondition(a.reserve("four") == nil)
        a.release("one", token: "wrong")
        precondition(a.count() == 3)
        a.release("one", token: one)
        let next = a.reserve("one")!
        precondition(next != one)
        a.release("one", token: one)
        precondition(a.isUsing("one"))
        a.markUnknown("one", token: one)
        precondition(a.markRunning("one", token: next))
        a.release("one", token: next)
        a.release("two", token: two)
        a.release("three", token: three)
        precondition(a.count() == 0)
        let concurrent = WarmAdmission()
        DispatchQueue.concurrentPerform(iterations: 100) { i in
            _ = concurrent.reserve("container-" + String(i))
        }
        precondition(concurrent.count() == 3)
        let duplicate = WarmAdmission()
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            _ = duplicate.reserve("same-container")
        }
        precondition(duplicate.count() == 1)
        print("PASS: capacity, duplicate, unknown, stale callbacks, concurrent reservation")
    }
}
