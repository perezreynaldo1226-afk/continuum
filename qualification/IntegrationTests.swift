import Foundation

// The tweak screen and the app admission, joined as in the app. Every app and
// every other LiveContainer copy is a process of its own that shares only files.

private struct Failure: Error { let name: String }
private func require(_ condition: Bool, _ name: String) throws {
    guard condition else { throw Failure(name: name) }
    print("PASS: " + name)
}

private func host(_ root: URL) -> WarmSessionCoordinator {
    WarmSessionCoordinator(root: root, probe: ContinuumProbe(
        processID: getpid(), bootID: nil, uptime: { 5000 }, isGone: { getpgid($0) == -1 && errno == ESRCH }),
        lockAppChanges: { TestLockAppChanges(root.appendingPathComponent("ContinuumAppChange-v1.lock").path) })
}

// The same calls as in LCTabView, without the parts that need iOS.
private func connect(_ host: WarmSessionCoordinator) {
    LCTweakAdmission.configure(prepare: { keys, body in
        let token = try host.beginPreparing(keys, onlyIfClosed: true)
        do { try await body() } catch {
            _ = host.endPreparing(token)
            throw error
        }
        guard host.endPreparing(token) else { throw Failure(name: "changed while signing") }
    }, change: { try host.changeApp($0, $1) })
}

private func tweaks(_ root: URL) -> URL { root.appendingPathComponent("Tweaks", isDirectory: true) }
private func open(_ host: WarmSessionCoordinator, _ app: String, folder: String?, noTweaks: Bool = false, _ root: URL) throws -> String {
    let keys = ContinuumTweakKeys.guestKeys(tweakRoot: tweaks(root).path, tweakFolder: folder, dontInjectTweakLoader: noTweaks)
    let token = try host.reserve(app, tweakKeys: keys)
    guard host.markRequested(app, token: token), host.markRunning(app, token: token, pid: getpid()) else { throw Failure(name: "not opened") }
    return token
}

// Another process: does one thing, says so, and waits to be ended.
private func child(_ action: String, _ root: URL) async throws {
    func hold() -> Never {
        FileHandle.standardOutput.write(Data("ready".utf8))
        while true { sleep(60) }
    }
    let host = host(root)
    connect(host)
    switch action {
    case "app": _ = try open(host, "app", folder: "Used", root); hold()
    case "app without tweaks": _ = try open(host, "app", folder: "Used", noTweaks: true, root); hold()
    case "sign": try await LCTweakAdmission.prepare(keys: LCTweakCompatibility.mutationKeys(for: tweaks(root).appendingPathComponent("Used"), isSubtree: false)) { hold() }
    default: try await LCTweakAdmission.prepare(keys: LCTweakCompatibility.mutationKeys(for: tweaks(root), isSubtree: false)) { hold() }
    }
}

private func during(_ action: String, _ root: URL, _ body: () async throws -> Void) async throws {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = ["child", root.path, action]
    process.standardOutput = pipe
    try process.run()
    defer { process.terminate(); process.waitUntilExit() }
    guard pipe.fileHandleForReading.readData(ofLength: 5) == Data("ready".utf8) else { throw Failure(name: action + " did not start") }
    try await body()
}

private func denial(_ body: () throws -> Void) -> WarmSessionCoordinator.Denial? {
    do { try body(); return nil } catch { return error as? WarmSessionCoordinator.Denial ?? .invalid }
}
private func denial(_ body: () async throws -> Void) async -> WarmSessionCoordinator.Denial? {
    do { try await body(); return nil } catch { return error as? WarmSessionCoordinator.Denial ?? .invalid }
}

@main
struct IntegrationTests {
    static func main() async throws {
        let arguments = CommandLine.arguments
        if arguments.count == 4, arguments[1] == "child" { return try await child(arguments[3], URL(fileURLWithPath: arguments[2], isDirectory: true)) }
        let work = URL(fileURLWithPath: arguments[1], isDirectory: true)
        var ran = false
        do { try LCTweakAdmission.change(keys: ["tweak:/x"]) { ran = true } } catch LCTweakValidationError.admissionUnavailable {}
        try require(!ran, "no tweak changes before the two parts are joined")

        func world() throws -> URL {
            let root = work.appendingPathComponent(UUID().uuidString, isDirectory: true)
            for name in ["Used", "Other"] {
                try FileManager.default.createDirectory(at: tweaks(root).appendingPathComponent(name), withIntermediateDirectories: true)
            }
            return root
        }
        // What the tweak screen asks for: delete or rename, sign all, install.
        func item(_ name: String, _ root: URL, to: String? = nil) -> [String] {
            LCTweakCompatibility.mutationKeys(forItem: tweaks(root).appendingPathComponent(name), in: tweaks(root), isFolder: true, isFramework: false,
                                              destinationURL: to.map { tweaks(root).appendingPathComponent($0) })
        }
        func inside(_ name: String, _ root: URL) -> [String] { LCTweakCompatibility.mutationKeys(for: tweaks(root).appendingPathComponent(name), isSubtree: false) }

        var root = try world()
        connect(host(root))
        let nothing = {}
        try await during("app", root) {
            try require(denial { try LCTweakAdmission.change(keys: item("Used", root), nothing) } == .inUse, "folder of an open app cannot be deleted")
            try require(denial { try LCTweakAdmission.change(keys: item("Used", root, to: "New"), nothing) } == .inUse, "nor renamed")
            try require(denial { try LCTweakAdmission.change(keys: item("Other", root, to: "Used"), nothing) } == .inUse, "nor replaced by another folder")
            try require(denial { try LCTweakAdmission.change(keys: inside("Used", root), nothing) } == .inUse, "nor get a new tweak")
            try require(await denial { try await LCTweakAdmission.prepare(keys: inside("Used", root), nothing) } == .inUse, "nor be signed")
            try require(denial { try LCTweakAdmission.change(keys: LCTweakCompatibility.mutationKeys(for: tweaks(root), isSubtree: false), nothing) } == .inUse, "tweaks for all apps stay as well")
            try require(denial { try LCTweakAdmission.change(keys: item("global", root), nothing) } == .inUse, "a new folder for all apps is refused")
            try require(denial { try LCTweakAdmission.change(keys: item("Other", root), nothing) } == nil, "another folder can be changed")
            try require(await denial { try await LCTweakAdmission.prepare(keys: inside("Other", root), nothing) } == nil, "and signed")
        }
        try await during("app without tweaks", root) {
            try require(denial { try LCTweakAdmission.change(keys: item("Used", root), nothing) } == nil, "an app without tweaks blocks nothing")
        }
        try require(denial { try LCTweakAdmission.change(keys: item("Used", root), nothing) } == nil, "free once the app is gone")

        root = try world()
        let mine = host(root)
        connect(mine)
        try await during("sign", root) {
            try require(denial { _ = try open(mine, "app", folder: "Used", root) } == .changing, "an app cannot open while its tweaks are signed")
            try require(denial { try LCTweakAdmission.change(keys: item("Used", root), nothing) } == .changing, "nor can they be deleted meanwhile")
            let other = try open(mine, "other", folder: "Other", root), plain = try open(mine, "plain", folder: "Used", noTweaks: true, root)
            try require(mine.release("other", token: other) && mine.release("plain", token: plain), "unrelated apps open normally")
        }
        try await during("sign all", root) {
            try require(denial { _ = try open(mine, "app", folder: "Other", root) } == .changing, "no app with tweaks opens while the shared ones are signed")
        }
        let token = try open(mine, "app", folder: "Used", root)
        try require(mine.release("app", token: token), "opens again after the signer has gone")

        // Symlinked global alias fails closed across processes; generated staging dir is skipped by dangling cleanup.
        let symRoot = work.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let symTarget = symRoot.appendingPathComponent("Target", isDirectory: true)
        let symOther = tweaks(symRoot).appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: symTarget, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: symOther, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: tweaks(symRoot).appendingPathComponent("global"), withDestinationURL: symTarget)
        let symHost = host(symRoot)
        connect(symHost)
        let symTok = try open(symHost, "symApp", folder: nil, symRoot)
        try require(denial { try LCTweakAdmission.change(keys: item("Other", symRoot), nothing) } == .inUse, "symlinked global alias fails closed across tweak mutations")
        _ = symHost.release("symApp", token: symTok)
        try require(ContinuumTweakKeys.shouldSkipDanglingSharedTweakItem(".continuum-stage-12345678-1234-1234-1234-1234567890AB.disabled", inUse: []), "generated staging dir excluded from dangling moves")
        try require(!ContinuumTweakKeys.shouldSkipDanglingSharedTweakItem(".continuum-stage-my-notes", inUse: []), "unrelated prefixed folder remains eligible")
    }
}
