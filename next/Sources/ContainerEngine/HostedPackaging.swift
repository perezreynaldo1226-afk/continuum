// Prepares a package for hosting on the Mac: an ordinary app's program is converted and the app signed with the
// owner's key, then packed again, so Continuum on the iPhone (signed with the same certificate) can run it without
// holding a key itself. Mac only (it packs with zip).

#if os(macOS)
import ContinuumCore
import ContinuumPackage
import Foundation

public enum HostedPackaging {
    /// Writes to `output` (which must not exist) `package` made ready for hosting, signed with `key`, and returns
    /// the new package's report. `work`: a new, empty folder for the steps, removed afterwards.
    public static func prepare(_ package: URL, into output: URL, key: BundleSigner.Key, work: URL) throws -> PackageReport {
        func refuse(_ why: String) -> EngineError { EngineError(.container, .invalidPackage, why) }
        guard !FileManager.default.fileExists(atPath: output.path) else { throw refuse("\(output.lastPathComponent) already exists.") }
        let report = try ContainerEngine().inspect(package)
        if case .failure(let why)? = ContainerEngine().assess(report)[.hosted] { throw why }
        defer { try? FileManager.default.removeItem(at: work) }
        let app = try ContainerEngine().unpack(package, report: report, into: work)
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("Info.plist")), format: nil) as? [String: Any]
        guard let executable = info?["CFBundleExecutable"] as? String, !executable.contains("/") else { throw refuse("The app doesn't name its program.") }
        if (try? HostedStore.checkLoadableProgram(app.appendingPathComponent(executable))) == nil {
            try HostedStore.convertForHosting(app: app, executable: executable, key: key)
        } else {
            _ = try BundleSigner.sign(bundle: app, entitlements: [:], key: key)
        }
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = work
        zip.arguments = ["-q", "-r", "-X", output.path, "Payload"]
        try zip.run(); zip.waitUntilExit()
        guard zip.terminationStatus == 0 else { throw refuse("The prepared app couldn't be packed.") }
        let prepared = try ContainerEngine().inspect(output)
        guard prepared.app.identifier == report.app.identifier, prepared.parts.allSatisfy(\.signed) else {
            throw refuse("The prepared package doesn't read back as the app, signed.")
        }
        return prepared
    }
}
#endif
