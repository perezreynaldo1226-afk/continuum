import Foundation

// Apple's device list, asked for only when the user presses the button: `xcrun devicectl list devices` with its
// versioned JSON written to a file in a private folder (0700) that is removed afterwards. It reads what CoreDevice
// knows; it pairs, trusts, installs and changes nothing.
//
// devicectl's JSON format is not yet qualified: it is to be read from one owner-authorized run, not guessed. Until
// then a successful run reports only the document's shape (JSONShape), with no device's name, identifier or state,
// and Continuum shows no device. No device appears in this code's tests either: they use pretend programs.
public enum DeviceListOutcome: Equatable, Sendable {
    case toolUnavailable            // xcrun couldn't run.
    case timedOut
    case failed(status: Int32)      // devicectl answered with an error; its words are not shown (they can name a device).
    case noResult                   // It exited normally but wrote no JSON.
    case unreadable                 // Too large, or not JSON.
    case formatNotQualified(JSONShape)
}

public struct DeviceInventory: Sendable {
    public static let mostJSON = 4 << 20
    public let xcrun: URL
    public let timeout: TimeInterval

    public init(xcrun: URL = URL(fileURLWithPath: "/usr/bin/xcrun"), timeout: TimeInterval = 30) {
        self.xcrun = xcrun
        self.timeout = timeout
    }

    public func arguments(json: URL) -> [String] {
        ["devicectl", "list", "devices", "--timeout", String(Int(timeout)), "--quiet",
         "--omit-deprecated-fields-in-json", "--json-output", json.path]
    }

    public func list() -> DeviceListOutcome {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("continuum-devices-" + UUID().uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            return .unreadable
        }
        defer { try? fm.removeItem(at: folder) }
        let json = folder.appendingPathComponent("devices.json")
        // devicectl's own limit is `timeout`; this one, a little longer, catches a tool that ignores it.
        let run = BoundedProcess(executable: xcrun, arguments: arguments(json: json), timeout: timeout + 10, limit: 64 << 10).run()
        switch run {
        case .couldNotStart, .signaled:
            return .toolUnavailable
        case .timedOut:
            return .timedOut
        case .outputIncomplete:
            return .unreadable
        case let .exited(status, _, _, _) where status != 0:
            return .failed(status: status)
        case .exited:
            break
        }
        guard let size = (try? fm.attributesOfItem(atPath: json.path))?[.size] as? Int else { return .noResult }
        guard size <= DeviceInventory.mostJSON, let data = try? Data(contentsOf: json), data.count == size,
              let shape = JSONShape(json: data) else { return .unreadable }
        return .formatNotQualified(shape)
    }
}
