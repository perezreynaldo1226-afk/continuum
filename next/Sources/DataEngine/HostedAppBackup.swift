// Backups of a hosted app's data, for keeping outside Continuum (a folder the user chose in Files), so they outlive
// Continuum itself. Built on the update backup (a checked copy, secrets left out) and export (one encrypted file,
// read back before it's kept). Restoring replaces the app's data with the backup's, whole.
import Foundation

public enum HostedAppBackup {
    public static let minimumPasswordLength = UpdateExport.minPasswordLength
    public static let fileExtension = "continuumbackup"

    public enum Problem: Error, Equatable, LocalizedError {
        public var errorDescription: String? { words }
        case weakPassword, wrongPassword, notEnoughSpace, notABackup, damaged, otherApp, exists, inUse, unreadable

        public var words: String {
            switch self {
            case .weakPassword: return "The password must have at least \(HostedAppBackup.minimumPasswordLength) characters."
            case .wrongPassword: return "That password doesn't open this backup."
            case .notEnoughSpace: return "There isn't enough free space."
            case .notABackup: return "That file isn't a Continuum backup."
            case .damaged: return "The backup is damaged."
            case .otherApp: return "That backup is of a different app."
            case .exists: return "A backup with that name is already there."
            case .inUse: return "The app's data changed while it was backed up. Try again."
            case .unreadable: return "The backup couldn't be read or written there."
            }
        }
    }

    /// Writes an encrypted backup of `data` (one app's data folder) to `target`. `work` is a folder in Continuum's
    /// own storage for the plain copy made first; it's removed afterwards, whatever happens.
    /// `settings`, when given, is a folder of the app's settings files, kept in the backup beside its data.
    public static func create(data: URL, settings: URL? = nil, identifier: String, to target: URL, password: String, work: URL, available: Int) throws {
        let copy = work.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: copy) }
        do {
            let sources: [UpdateBackup.Source] = [.init(name: "Data", url: data)] + (settings.map { [.init(name: "Settings", url: $0)] } ?? [])
            _ = try UpdateBackup.create(sources, in: copy, owner: owner(identifier), now: Date(),
                                        available: available, isClosed: { true })
            _ = try UpdateExport.create(copy, to: target, password: password, confirmed: Set(UpdateExport.Confirmation.allCases),
                                        available: available)
        } catch { throw problem(error) }
    }

    /// Replaces `data` with the backup's data. The backup must be of the same app (`identifier`). The old data is
    /// kept until the new data is in place, then removed.
    /// `settings` is given the backup's settings folder, if it has one, once the data is back (before it's removed).
    public static func restore(_ file: URL, identifier: String, password: String, into data: URL, work: URL, available: Int,
                               settings: (URL) throws -> Void = { _ in }) throws {
        let opened = work.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: opened) }
        let backup: UpdateBackup
        do {
            _ = try UpdateExport.open(file, into: opened, password: password, available: available)
            backup = try UpdateBackup.verify(opened).backup
        } catch { throw problem(error) }
        guard backup.owner.hostIdentifier == identifier else { throw Problem.otherApp }
        let restored = opened.appendingPathComponent(UpdateBackup.data).appendingPathComponent("Data")
        let manager = FileManager.default
        if !manager.fileExists(atPath: restored.path) { try manager.createDirectory(at: restored, withIntermediateDirectories: true) }
        let aside = data.deletingLastPathComponent().appendingPathComponent(".restoring-\(UUID().uuidString)")
        try manager.moveItem(at: data, to: aside)
        do { try manager.moveItem(at: restored, to: data) } catch {
            try? manager.moveItem(at: aside, to: data)
            throw Problem.unreadable
        }
        try? manager.removeItem(at: aside)
        let savedSettings = opened.appendingPathComponent(UpdateBackup.data).appendingPathComponent("Settings")
        if manager.fileExists(atPath: savedSettings.path) { try settings(savedSettings) }
    }

    /// The name for a new backup of an app, such as "Probe 2027-01-02 0930.continuumbackup".
    public static func fileName(app: String, at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmmss"
        let safe = app.map { "/:\\\\".contains($0) ? "-" : $0 }
        return "\(String(safe)) \(formatter.string(from: date)).\(fileExtension)"
    }

    static func owner(_ identifier: String) -> CopyIdentity {
        CopyIdentity(sequence: 0, version: "", build: "", team: "",
                     bundles: [InstalledBundle(path: "", identifier: identifier, appGroups: [], usesHostProfile: false)])
    }

    static func problem(_ error: Error) -> Error {
        switch error {
        case let known as Problem: return known
        case UpdateExportError.weakPassword: return Problem.weakPassword
        case UpdateExportError.wrongPassword: return Problem.wrongPassword
        case UpdateExportError.notEnoughSpace, UpdateBackupError.notEnoughSpace: return Problem.notEnoughSpace
        case UpdateExportError.notAnExport, UpdateExportError.unsupportedVersion: return Problem.notABackup
        case UpdateExportError.damaged, UpdateBackupError.damaged: return Problem.damaged
        case UpdateExportError.exists: return Problem.exists
        case UpdateBackupError.changedWhileCopying, UpdateBackupError.inUse: return Problem.inUse
        default: return Problem.unreadable
        }
    }
}
