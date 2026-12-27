import Foundation

@main
struct RenewalPolicyTests {
    enum Failure: Error { case assertion(String) }
    static func check(_ condition: Bool, _ name: String) throws {
        guard condition else { throw Failure.assertion(name) }
        print("PASS: " + name)
    }
    static func rejects(_ name: String, _ f: () throws -> Void) throws {
        do { try f() } catch {
            print("PASS: " + name)
            return
        }
        throw Failure.assertion(name)
    }
    static func main() throws {
        let args = CommandLine.arguments
        let location = URL(fileURLWithPath: args[2], isDirectory: true)
        let policy = ContinuumRenewalPolicy(directory: location)
        let app = ContinuumRenewalPolicy.Identity(originalID: "com.example.app", protected: false)
        let other = ContinuumRenewalPolicy.Identity(originalID: "com.example.other", protected: false)
        let manager = ContinuumRenewalPolicy.Identity(originalID: "com.example.manager", protected: true)
        switch args[1] {
        case "pause":
            try check(try !policy.isPaused(app), "defaults enabled")
            try policy.setPaused(true, for: app)
            try check(try policy.isPaused(app), "pause persisted")
            try check(try !policy.isPaused(other), "other app unaffected")
            try rejects("protected manager cannot pause") { try policy.setPaused(true, for: manager) }
            try check(try !policy.isPaused(manager), "manager protected")
        case "reopen":
            try check(try policy.isPaused(app), "pause survives new process")
            try rejects("mixed batch rejected") { try policy.requireEligible([other, app]) }
            try policy.requireEligible([manager, other])
            try policy.setPaused(false, for: app)
        case "resume":
            try check(try !policy.isPaused(app), "resume survives restart")
            try policy.requireEligible([manager, app, other])
            let files = try FileManager.default.contentsOfDirectory(at: location, includingPropertiesForKeys: nil)
            for file in files { try Data("invalid".utf8).write(to: file) }
            try rejects("corrupted preference does not dispatch") { try policy.requireEligible([app]) }
            for file in files where file.pathExtension == "json" {
                try Data("{\"schema\":1,\"originalID\":\"com.example.other\",\"paused\":false}".utf8).write(to: file)
            }
            try rejects("mismatched identity preference rejected") { try policy.requireEligible([app]) }
            for file in files where file.pathExtension == "json" {
                try Data(repeating: 0x20, count: 65_537).write(to: file)
            }
            try rejects("oversized preference rejected") { try policy.requireEligible([app]) }
            let targetFile = location.appendingPathComponent("symlink-target.json")
            try Data("{\"schema\":1,\"originalID\":\"com.example.app\",\"paused\":false}".utf8).write(to: targetFile)
            for file in files where file.pathExtension == "json" {
                try FileManager.default.removeItem(at: file)
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: targetFile)
            }
            try rejects("symlink preference rejected") { try policy.requireEligible([app]) }
            let file = location.appendingPathComponent("not-directory")
            try Data().write(to: file)
            let unavailable = ContinuumRenewalPolicy(directory: file)
            try rejects("unavailable storage does not dispatch") { try unavailable.requireEligible([app]) }
            try rejects("invalid identity") { try policy.setPaused(true, for: .init(originalID: "", protected: false)) }
        default: throw Failure.assertion("invalid scenario")
        }
    }
}
