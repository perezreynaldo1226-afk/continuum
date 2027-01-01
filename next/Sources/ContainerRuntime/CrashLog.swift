// Problem reports: when Continuum or a hosted app ends unexpectedly, the next launch says what happened (the error
// code: a signal like SIGSEGV or an exception's name and reason, where in the code, what was running, and the last
// lines it printed), so the owner can copy the report and pass it on. Nothing is sent anywhere.
//
// The crash itself is written from a signal handler, so only async-signal-safe calls are used there: a file opened
// in advance, write(), and backtrace_symbols_fd(). Everything else happens at the next launch.

import Darwin
import Foundation

public enum CrashLog {
    public struct Report: Identifiable, Sendable {
        public let id: String          // the file name
        public let date: Date
        public let code: String        // like "SIGSEGV (signal 11)" or "NSInvalidArgumentException"
        public let running: String     // what was running
        public let text: String        // the whole report, to copy
    }

    nonisolated(unsafe) static var crashFD: Int32 = -1
    nonisolated(unsafe) static var folder: URL?

    static let signals: [(Int32, StaticString)] = [
        (SIGSEGV, "SIGSEGV (signal 11): a bad memory access\n"), (SIGBUS, "SIGBUS (signal 10): a bad memory access\n"),
        (SIGILL, "SIGILL (signal 4): an illegal instruction\n"), (SIGTRAP, "SIGTRAP (signal 5): a failed check (Swift fatal error, force unwrap, or out of range)\n"),
        (SIGABRT, "SIGABRT (signal 6): the program stopped itself (an uncaught exception or abort)\n"),
        (SIGFPE, "SIGFPE (signal 8): an arithmetic error\n"), (SIGSYS, "SIGSYS (signal 12): a bad system call\n"),
    ]

    /// Starts recording for this run. `running`: what runs, in words (Continuum, or a hosted app's name and version).
    /// Call first thing at launch, before a hosted app starts.
    public static func start(in folder: URL, running: String) {
        let manager = FileManager.default
        try? manager.createDirectory(at: folder.appendingPathComponent("reports"), withIntermediateDirectories: true)
        self.folder = folder
        // A crash in the last run becomes a report before anything of this run is written.
        collectCrash(in: folder)
        // What is running, for the report.
        try? Data("\(running)\n\(ISO8601DateFormatter().string(from: Date()))\n".utf8).write(to: folder.appendingPathComponent("running.txt"), options: .atomic)
        // This run's printed output goes to a file, so the last lines before a crash are kept (Swift's fatal error
        // messages are printed there). It starts empty each run.
        let output = folder.appendingPathComponent("output.txt").path
        let outFD = open(output, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        if outFD >= 0, isatty(STDERR_FILENO) == 0 {
            dup2(outFD, STDERR_FILENO); dup2(outFD, STDOUT_FILENO)
            setvbuf(stdout, nil, _IOLBF, 0)   // each line reaches the file at once, so a crash doesn't lose it
        }
        if outFD >= 0 { close(outFD) }
        // Opened now, used only if a crash happens.
        crashFD = open(folder.appendingPathComponent("crash.txt").path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        for (number, _) in signals {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = handle
            sigemptyset(&action.sa_mask)
            action.sa_flags = 0
            sigaction(number, &action, nil)
        }
        NSSetUncaughtExceptionHandler { exception in
            let text = "EXCEPTION \(exception.name.rawValue): \(exception.reason ?? "no reason given")\n"
                + exception.callStackSymbols.prefix(40).joined(separator: "\n") + "\n"
            if CrashLog.crashFD >= 0 { _ = text.withCString { write(CrashLog.crashFD, $0, strlen($0)) } }
        }
    }

    /// Records a problem that didn't crash (a hosted app that couldn't start), as a report.
    public static func note(_ code: String, _ detail: String, running: String) {
        guard let folder else { return }
        save(code: code, running: running, body: detail, in: folder)
    }

    /// Turns a crash from the last run into a report (done by `start`).
    @discardableResult
    static func collectCrash(in folder: URL) -> Report? {
        let manager = FileManager.default
        let crash = folder.appendingPathComponent("crash.txt")
        var newest: Report?
        if let data = try? Data(contentsOf: crash), !data.isEmpty, let text = String(data: data, encoding: .utf8) {
            let running = (try? String(contentsOf: folder.appendingPathComponent("running.txt"), encoding: .utf8))?
                .split(separator: "\n").first.map(String.init) ?? "Unknown"
            let output = (try? String(contentsOf: folder.appendingPathComponent("output.txt"), encoding: .utf8)) ?? ""
            let lastLines = output.split(separator: "\n", omittingEmptySubsequences: false).suffix(40).joined(separator: "\n")
            let first = text.split(separator: "\n").first.map(String.init) ?? "Unknown"
            let code = first.hasPrefix("EXCEPTION ") ? String(first.dropFirst(10).prefix { $0 != ":" }) : String(first.prefix { $0 != ":" })
            newest = save(code: code, running: running, body: text + "\nLast printed lines:\n" + lastLines, in: folder)
            try? manager.removeItem(at: crash)
        }
        return newest
    }

    /// Reports not yet shown to the owner, newest first; asking marks them shown.
    public static func unseen(in folder: URL) -> [Report] {
        let seenFile = folder.appendingPathComponent("seen.txt")
        let seen = Set(((try? String(contentsOf: seenFile, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))
        let all = reports(in: folder)
        try? Data(all.map(\.id).joined(separator: "\n").utf8).write(to: seenFile, options: .atomic)
        return all.filter { !seen.contains($0.id) }
    }

    @discardableResult
    static func save(code: String, running: String, body: String, in folder: URL) -> Report {
        let date = Date()
        let device = ProcessInfo.processInfo.operatingSystemVersionString
        let text = "Continuum problem report\nCode: \(code)\nWhile running: \(running)\nWhen: \(ISO8601DateFormatter().string(from: date))\nSystem: \(device)\n\n\(body)"
        let name = "\(Int(date.timeIntervalSince1970))-\(UUID().uuidString.prefix(6)).txt"
        let reports = folder.appendingPathComponent("reports")
        try? Data(text.utf8).write(to: reports.appendingPathComponent(name), options: .atomic)
        // Keep the 20 newest.
        let all = ((try? FileManager.default.contentsOfDirectory(atPath: reports.path)) ?? []).sorted()
        for old in all.dropLast(20) { try? FileManager.default.removeItem(at: reports.appendingPathComponent(old)) }
        return Report(id: name, date: date, code: code, running: running, text: text)
    }

    public static func reports(in folder: URL) -> [Report] {
        let reports = folder.appendingPathComponent("reports")
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: reports.path)) ?? []).sorted().reversed()
        return names.compactMap { name in
            guard let text = try? String(contentsOf: reports.appendingPathComponent(name), encoding: .utf8) else { return nil }
            let lines = text.split(separator: "\n").map(String.init)
            func field(_ key: String) -> String { lines.first { $0.hasPrefix(key) }.map { String($0.dropFirst(key.count)) } ?? "" }
            let seconds = Double(name.prefix { $0 != "-" }) ?? 0
            return Report(id: name, date: Date(timeIntervalSince1970: seconds), code: field("Code: "), running: field("While running: "), text: text)
        }
    }

    public static func remove(_ report: Report, in folder: URL) {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("reports").appendingPathComponent(report.id))
    }
}

/// The signal handler: writes the signal's line and the call stack to the file opened in advance, then lets the
/// signal end the process as it would have.
private func handle(_ number: Int32) {
    let fd = CrashLog.crashFD
    if fd >= 0 {
        for (candidate, line) in CrashLog.signals where candidate == number {
            _ = write(fd, line.utf8Start, line.utf8CodeUnitCount)
        }
        var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 64)
        let count = backtrace(&frames, 64)
        backtrace_symbols_fd(&frames, count, fd)
    }
    signal(number, SIG_DFL)
    raise(number)
}
