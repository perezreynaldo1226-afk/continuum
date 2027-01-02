#if os(macOS)
import ConnectEngine
import ContinuumCore
import Darwin
import Foundation

/// A narrowly scoped file channel, not a general-purpose device file browser.
/// Only the selected Sentinel container and fixed request-specific names.
struct CoreDeviceHandoffChannel: MacHandoffChannel {
    func request(_ binding: HandoffBinding) throws -> IdentityHandoffRequest {
        try read("continuum-handoff-request.json", binding: binding)
    }

    func receipt(_ request: IdentityHandoffRequest, binding: HandoffBinding) throws -> IdentityHandoffReceipt {
        try read(request.receiptFilename, binding: binding)
    }

    func deliver(_ payload: Data, request: IdentityHandoffRequest, binding: HandoffBinding) -> HandoffCopyResult {
        guard payload.count <= 256 * 1024, !payload.isEmpty,
              binding.matches(request, now: Date()) else {
            return HandoffCopyResult(reportedSuccess: false, cleanupConfirmed: true)
        }
        let fm = FileManager.default
        let root: URL
        do { root = try temporary() }
        catch { return HandoffCopyResult(reportedSuccess: false, cleanupConfirmed: false) }
        var copied = false
        do {
            let file = root.appendingPathComponent(request.stagedFilename)
            let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw MacCertificateHandoff.refusal() }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: payload)
            try handle.close()
            copied = run("to", source: file.path, destination: "Documents/" + request.stagedFilename, binding: binding)
        } catch { copied = false }
        let removed: Bool
        do { try fm.removeItem(at: root); removed = true }
        catch { removed = false }
        return HandoffCopyResult(reportedSuccess: copied, cleanupConfirmed: removed)
    }

    private func read<T: Decodable>(_ name: String, binding: HandoffBinding) throws -> T {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(name)
        guard run("from", source: "Documents/" + name, destination: file.path, binding: binding) else {
            throw MacCertificateHandoff.refusal()
        }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw MacCertificateHandoff.refusal() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= 16 * 1024,
              let data = try handle.read(upToCount: 16 * 1024 + 1), data.count == Int(info.st_size)
        else { throw MacCertificateHandoff.refusal() }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw MacCertificateHandoff.refusal() }
    }

    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("continuum-handoff-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }

    private func run(_ direction: String, source: String, destination: String, binding: HandoffBinding) -> Bool {
        // The passphrase is never an argument or environment variable.
        let result = BoundedProcess(executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: ["devicectl", "device", "copy", direction, "--device", binding.device.value,
                        "--domain-type", "appDataContainer", "--domain-identifier", binding.identifier,
                        "--source", source, "--destination", destination, "--timeout", "15"],
            timeout: 20, limit: 64 << 10).run()
        if case let .exited(status, _, _, truncated) = result { return status == 0 && !truncated }
        return false
    }
}
#endif
