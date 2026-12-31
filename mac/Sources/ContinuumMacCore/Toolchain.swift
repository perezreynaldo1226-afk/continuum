import Foundation
import Dispatch

public enum ToolchainStatus: Equatable, Sendable {
    case notChecked, available, unavailable, timedOut, unableToRun
}

// Explicitly invoked, local-only tooling probe. Does not enumerate devices,
// contact Apple, install a package or examine credentials.
public enum ToolchainProbe {
    public static func check() -> ToolchainStatus {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["--find", "devicectl"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return .unableToRun }
        guard exited.wait(timeout: .now() + 8) == .success else {
            if process.isRunning { process.terminate() }
            return .timedOut
        }
        return classify(exitedNormally: process.terminationReason == .exit,
                        status: process.terminationStatus)
    }

    static func classify(exitedNormally: Bool, status: Int32) -> ToolchainStatus {
        guard exitedNormally else { return .unableToRun }
        return status == 0 ? .available : .unavailable
    }
}
