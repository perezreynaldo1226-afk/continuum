import Combine
import Foundation

// Stand-ins for the engine types EngineWorld uses, and for ContinuumThread's values; only for ContinuumShellTests.
enum ThreadReadiness: Hashable { case ready, expired, unknown }
struct ThreadSegment { let id: String; let name: String; let apps: Int; let readiness: ThreadReadiness }
final class LCAppInfo: NSObject {
    let name: String; var isLocked = false, isHidden = false
    init(_ name: String) { self.name = name }
    func displayName() -> String? { name }
}
final class LCAppModel: NSObject, ObservableObject {
    let appInfo: LCAppInfo; let bundleIdentifier: String
    var running = false, launches = 0
    var isAppRunning: Bool { running }
    var isSigningInProgress = false
    init(_ name: String, _ bundle: String) { appInfo = LCAppInfo(name); bundleIdentifier = bundle }
    var gridIdentifier: String { bundleIdentifier + "|" + appInfo.name }
    func runApp() async throws {
        launches += 1
        if launches > 1 { throw NSError(domain: "Engine", code: 1, userInfo: [NSLocalizedDescriptionKey: "launch error"]) }
    }
}
final class SharedModel: ObservableObject { @Published var apps: [LCAppModel] = [] }
final class DataManager { static let shared = DataManager(); let model = SharedModel() }
enum LCUtils {
    nonisolated(unsafe) static var allow = true
    nonisolated(unsafe) static var whileAsking: () -> Void = {}
    static func authenticateUser() async throws -> Bool { whileAsking(); return allow }
}
