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

// `waitUntilExit` depends on the run loop of its thread. An async function has no
// thread of its own, so this waits for the call that the system makes instead.
private final class Ending {
    private let process: Process, ended = DispatchSemaphore(value: 0)
    init(_ process: Process) {
        self.process = process
        process.terminationHandler = { [ended] _ in ended.signal() }
    }
    func end() {
        // A process started from a background thread can have the usual signal
        // blocked, and then never ends.
        kill(process.processIdentifier, SIGKILL)
        ended.wait()
    }
}

private func during(_ action: String, _ root: URL, _ body: () async throws -> Void) async throws {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = ["child", root.path, action]
    process.standardOutput = pipe
    let ending = Ending(process)
    print("start: " + action)
    try process.run()
    defer { ending.end(); print("end: " + action) }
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
        // So that a log shows how far it came.
        setvbuf(stdout, nil, _IOLBF, 0)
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

        // The folder for all apps can be a link. PrepReaderTests.m has the same cases.
        func link(_ name: String, to target: String, _ root: URL) throws {
            try FileManager.default.createSymbolicLink(atPath: tweaks(root).appendingPathComponent(name).path, withDestinationPath: target)
        }
        func keys(_ root: URL, _ folder: String? = nil) -> [String] {
            ContinuumTweakKeys.guestKeys(tweakRoot: tweaks(root).path, tweakFolder: folder, dontInjectTweakLoader: false)
        }
        root = try world()
        let real = ContinuumTweakKeys.normalizePath(tweaks(root).path)
        try require(keys(root) == ["tweak:" + real, "tweak:" + real + "/global"], "a missing folder for all apps keeps its own name")
        try link("global", to: "Other", root)
        try require(keys(root) == ["tweak:" + real, "tweak:" + real + "/Other"], "a linked one has the name of what it leads to")
        connect(host(root))
        try await during("app", root) {
            try require(denial { try LCTweakAdmission.change(keys: inside("global", root), nothing) } == .inUse, "tweaks for all apps cannot change through the link")
            try require(denial { try LCTweakAdmission.change(keys: item("Other", root), nothing) } == .inUse, "nor through the folder it leads to")
        }
        for (target, name) in [("../Outside", "outside the tweaks"), ("Missing", "to nothing"), ("global", "to itself")] {
            root = try world()
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Outside"), withIntermediateDirectories: true)
            try link("global", to: target, root)
            try require(keys(root) == ["tweak:*"], "a link \(name) counts as every tweak")
        }
        root = try world()
        try link("Lost", to: "Missing", root)
        try require(keys(root, "Lost") == ["tweak:*"], "so does an app folder that leads to nothing")

        // Links further down. The app holds its own folder, not what these lead
        // to, so they are never loaded. PrepReaderTests.m runs the loader itself.
        root = try world()
        connect(host(root))
        func put(_ path: String) throws {
            let file = tweaks(root).appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: file)
        }
        func isReal(_ folder: String, _ name: String, isFolder: Bool = false) -> Bool { TestIsReal(tweaks(root).appendingPathComponent(folder).path, name, isFolder ? 1 : 0) == 1 }
        for path in ["Other/B.dylib", "Other/B.framework/B", "Used/A.dylib", "Used/Deep/A.dylib", "Used/A.framework/A", "Used/Bad.framework/Info.plist", "global/A.dylib"] { try put(path) }
        try require(isReal("Used", "A.dylib") && isReal("Used", "Deep", isFolder: true) && isReal("Used/Deep", "A.dylib") && isReal("Used", "A.framework", isFolder: true)
                    && isReal("Used/A.framework", "A") && isReal("global", "A.dylib"), "real tweaks are loaded")
        for folder in ["Used", "global"] {
            try link(folder + "/L.dylib", to: "../Other/B.dylib", root)
            try link(folder + "/L.framework", to: "../Other/B.framework", root)
            try link(folder + "/Loop", to: ".", root)
            try require(!isReal(folder, "L.dylib") && !isReal(folder, "L.framework", isFolder: true) && !isReal(folder, "L.framework/B") && !isReal(folder, "Loop", isFolder: true),
                        "no link in \(folder) is followed")
        }
        try link("Used/Bad.framework/Bad", to: "../../Other/B.dylib", root)
        for name in ["Bad", "../../Other/B.dylib", "../A.dylib", "", ".", "..", "/", "Info.plist/", "Missing", "Info.plist/x"] {
            try require(!isReal("Used/Bad.framework", name) && !isReal("Used/Bad.framework", name, isFolder: true), "main file '\(name)' is refused")
        }
        let bad = tweaks(root).appendingPathComponent("Used/Bad.framework"), good = tweaks(root).appendingPathComponent("Used/A.framework")
        try require(LCTweakCompatibility.isInside(good.appendingPathComponent("A"), good), "a framework is signed")
        for name in ["Bad", "../../Other/B.dylib", ""] {
            try require(!LCTweakCompatibility.isInside(bad.appendingPathComponent(name), bad), "nothing is signed through '\(name)'")
        }
        try await during("app", root) {
            try require(await denial { try await LCTweakAdmission.prepare(keys: inside("Other", root), nothing) } == nil, "which is needed, because the other tweak can be signed meanwhile")
        }

        // A tweak that is still being installed. Moving it would take it away
        // from the lock of its owner, and the keys alone do not refuse that.
        root = try world()
        connect(host(root))
        let name = LCTweakCompatibility.makeStagingDirectoryName(), stage = tweaks(root).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        var fd = try LCTweakCompatibility.acquireStagingLock(in: stage)
        defer { LCTweakCompatibility.releaseStagingLock(&fd) }
        try await during("sign all", root) {
            let moves = ContinuumTweakKeys.moveKeys(from: stage.path, to: root.appendingPathComponent("Private/" + name).path)
            try require(denial { try LCTweakAdmission.change(keys: moves, nothing) } == nil, "the keys do not protect an unfinished tweak")
        }
        try require(LCTweakCompatibility.isStagingDirectoryName(name) && !LCTweakCompatibility.isStagingDirectoryName("Used"), "so it is known by its name")
    }
}
