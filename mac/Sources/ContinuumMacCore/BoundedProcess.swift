import Foundation
import Dispatch

// One run of a fixed program with a fixed argument list: never a shell, never interpolated text.
// Both outputs are drained while the program runs, so it can't block on a full pipe, and each keeps
// at most `limit` bytes. Past `timeout` the program is asked to stop, then killed.
public enum ProcessOutcome: Equatable, Sendable {
    case couldNotStart
    case timedOut
    case signaled(Int32)
    case exited(status: Int32, stdout: Data, stderr: Data, truncated: Bool)
}

public struct BoundedProcess: Sendable {
    public let executable: URL
    public let arguments: [String]
    public let timeout: TimeInterval
    public let limit: Int

    public init(executable: URL, arguments: [String], timeout: TimeInterval, limit: Int = 1 << 20) {
        self.executable = executable
        self.arguments = arguments
        self.timeout = timeout
        self.limit = limit
    }

    public func run() -> ProcessOutcome {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let outBuffer = Capped(limit), errBuffer = Capped(limit)
        let drained = DispatchGroup()
        for (pipe, buffer) in [(out, outBuffer), (err, errBuffer)] {
            drained.enter()
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    drained.leave()
                } else {
                    buffer.append(data)
                }
            }
        }
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            for pipe in [out, err] {
                pipe.fileHandleForReading.readabilityHandler = nil
                try? pipe.fileHandleForWriting.close()
            }
            return .couldNotStart
        }
        // This process's copies of the write ends, so the readers see the end once the program exits.
        try? out.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()
        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                exited.wait()
            }
        }
        _ = drained.wait(timeout: .now() + 2)
        if timedOut { return .timedOut }
        if process.terminationReason == .uncaughtSignal { return .signaled(process.terminationStatus) }
        return .exited(status: process.terminationStatus, stdout: outBuffer.data, stderr: errBuffer.data,
                       truncated: outBuffer.truncated || errBuffer.truncated)
    }
}

private final class Capped: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var kept = Data()
    private var over = false

    init(_ limit: Int) { self.limit = limit }

    func append(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        let room = limit - kept.count
        if data.count > room { over = true }
        if room > 0 { kept.append(data.prefix(room)) }
    }

    var data: Data { lock.lock(); defer { lock.unlock() }; return kept }
    var truncated: Bool { lock.lock(); defer { lock.unlock() }; return over }
}
