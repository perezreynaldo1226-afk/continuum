// The Container engine: import and inspection first. Reading is the shared ContinuumPackage readers (ZipArchive,
// PackageInspection, CodeSignatureReader, ProgramFacts); this engine adds frameworks, architectures, App Store
// encryption and the native/hosted assessment. Preparing, running and stopping hosted apps come next.

import ContinuumCore
import ContinuumPackage
import Foundation

public struct ContainerEngine: ContainerEngineAPI {
    public static let capabilities = [
        EngineCapability(.container, "inspect", .macOnly, "Reads packages on the Mac in tests; the same code builds for iOS."),
        EngineCapability(.container, "run hosted", .simulated, "In the simulator: apps built to be loaded, with their own data. Ordinary apps are converted and re-signed; running them needs your certificate (iPhone)."),
    ]

    public init() {}

    static func refuse(_ why: String) -> EngineError { EngineError(.container, .invalidPackage, why) }

    public func inspect(_ package: URL) throws -> PackageReport {
        // The digest is taken before and after, and everything in between is read from the same file: the report is
        // of exactly the bytes its digest names.
        let before = try Self.digest(package)
        let zip: ZipArchive
        do { zip = try ZipArchive(source: try FileSource(package)) } catch { throw Self.refuse(Self.explain(error)) }
        let evidence: PackageEvidence
        do { evidence = try PackageInspection.inspect(zip: zip, size: before.size, digest: before.sha256) } catch {
            throw Self.refuse(Self.explain(error))
        }
        let root = "Payload/\(evidence.appName)/"
        var notes = evidence.notes
        var parts: [PackageReport.Part] = []
        for bundle in [evidence.app] + evidence.extensions {
            let folder = root + (bundle.path.isEmpty ? "" : bundle.path + "/")
            let program = try read(zip, folder + bundle.executable)
            let facts: ProgramFacts
            do { facts = try ProgramFacts.read(program) } catch {
                throw Self.refuse("\(bundle.path.isEmpty ? "The app" : bundle.path)'s program isn't a valid program file.")
            }
            let claims = try? evidence.claims[bundle.path]?.get()
            parts.append(.init(kind: bundle.kind == .app ? .app : .appExtension, path: bundle.path, identifier: bundle.identifier,
                               executable: bundle.executable, version: bundle.version, minimumOS: bundle.minimumOS,
                               architectures: facts.architectures, encrypted: facts.encrypted, signed: claims != nil,
                               entitlementKeys: claims?.entitlementKeys ?? []))
        }
        // Frameworks directly inside the app: reported, not refused when one can't be read.
        let frameworks = Set(zip.entries.compactMap { entry -> String? in
            let rest = entry.name.dropFirst(root.count).split(separator: "/")
            guard entry.name.hasPrefix(root), rest.count >= 2, rest[0] == "Frameworks", rest[1].hasSuffix(".framework") else { return nil }
            return "Frameworks/\(rest[1])"
        })
        for path in frameworks.sorted() {
            do { parts.append(try framework(zip, root: root, path: path)) } catch let error as EngineError {
                notes.append("\(path) couldn't be read: \(error.message)")
            }
        }
        if parts.contains(where: \.encrypted) { notes.append("Parts are encrypted for the App Store; they can't run here.") }
        guard try Self.digest(package) == before else { throw Self.refuse("The package changed while it was read.") }
        let name = evidence.displayName ?? evidence.appName.replacingOccurrences(of: ".app", with: "")
        return PackageReport(digest: before, appFolder: evidence.appName, name: name, parts: parts, notes: notes)
    }

    public func assess(_ report: PackageReport) -> [ExecutionMode: Result<Void, EngineError>] {
        let app = report.app
        func no(_ why: String) -> Result<Void, EngineError> { .failure(EngineError(.container, .unsupported, why)) }
        var native: Result<Void, EngineError> = .success(())
        var hosted: Result<Void, EngineError> = .success(())
        if report.parts.contains(where: \.encrypted) {
            native = no("It is encrypted for the App Store.")
            hosted = native
        } else if !app.architectures.contains(where: { $0.hasPrefix("arm64") }) {
            native = no("It has no arm64 program.")
            hosted = native
        }
        // Extensions don't stop it running inside Continuum; they're among its limits there (hostedLimits).
        return [.native: native, .hosted: hosted]
    }

    /// What won't work when the app runs inside Continuum, in plain words, from its extensions and the Apple services
    /// its signature claims. Those services are tied to the app's own App ID and Apple's servers, which a hosted app
    /// doesn't have. Claims only: an unsigned app's services can't be known, so it gets no entries for them.
    public static func hostedLimits(_ report: PackageReport) -> [String] {
        var limits: [String] = []
        let extensions = report.parts.filter { $0.kind == .appExtension }
        if !extensions.isEmpty {
            let names = extensions.map { $0.path.split(separator: "/").last.map { String($0.dropLast(6)) } ?? $0.path }
            limits.append("Its widgets, share options, keyboards and other extensions (\(names.joined(separator: ", "))) won't appear.")
        }
        let keys = Set(report.parts.filter { $0.kind != .framework }.flatMap(\.entitlementKeys))
        let services: [(keys: [String], words: String)] = [
            (["aps-environment"], "Push notifications won't arrive."),
            (["com.apple.developer.icloud-services", "com.apple.developer.icloud-container-identifiers",
              "com.apple.developer.ubiquity-kvstore-identifier", "com.apple.developer.ubiquity-container-identifiers"], "iCloud sync won't work."),
            (["com.apple.developer.applesignin"], "Sign in with Apple won't work; use another way to sign in."),
            (["com.apple.developer.associated-domains"], "Links to its website won't open it, and saved passwords for its site may not fill in."),
            (["com.apple.developer.in-app-payments"], "Apple Pay won't work."),
            (["com.apple.developer.healthkit"], "Health data won't be available."),
            (["com.apple.developer.homekit"], "Home accessories won't be available."),
            (["com.apple.developer.game-center"], "Game Center won't work."),
            (["com.apple.developer.networking.networkextension"], "Its VPN or network filter won't work."),
            (["com.apple.developer.siri"], "Siri won't know about it."),
            (["com.apple.developer.nfc.readersession.formats"], "NFC reading won't work."),
            (["com.apple.developer.carplay-audio", "com.apple.developer.carplay-maps", "com.apple.developer.carplay-messaging"], "It won't appear in CarPlay."),
            (["com.apple.developer.weatherkit"], "Its weather data may not load."),
        ]
        for service in services where service.keys.contains(where: keys.contains) { limits.append(service.words) }
        return limits
    }

    // MARK: Reading

    private func read(_ zip: ZipArchive, _ name: String) throws -> Data {
        guard let entry = zip.entry(name), !entry.isDirectory else { throw Self.refuse("\(name) is missing.") }
        do { return try zip.read(entry) } catch { throw Self.refuse(Self.explain(error)) }
    }

    private func framework(_ zip: ZipArchive, root: String, path: String) throws -> PackageReport.Part {
        let folder = root + path + "/"
        guard let info = (try? PropertyListSerialization.propertyList(from: read(zip, folder + "Info.plist"), format: nil)) as? [String: Any],
              let identifier = info["CFBundleIdentifier"] as? String, !identifier.isEmpty else {
            throw Self.refuse("its Info.plist is missing or has no identifier")
        }
        let executable = info["CFBundleExecutable"] as? String
        var facts = ProgramFacts(architectures: [], encrypted: false)
        var claims: SignatureClaims?
        if let executable {
            guard !executable.contains("/"), executable != ".", executable != ".." else { throw Self.refuse("its program name is unsafe") }
            let program = try read(zip, folder + executable)
            do { facts = try ProgramFacts.read(program) } catch { throw Self.refuse("its program isn't a valid program file") }
            claims = try? CodeSignatureReader.claims(program)
        }
        return .init(kind: .framework, path: path, identifier: identifier, executable: executable,
                     version: info["CFBundleShortVersionString"] as? String, minimumOS: info["MinimumOSVersion"] as? String,
                     architectures: facts.architectures, encrypted: facts.encrypted, signed: claims != nil,
                     entitlementKeys: claims?.entitlementKeys ?? [])
    }

    static func explain(_ error: Error) -> String {
        switch error {
        case PackageProblem.archive(let zip): return "The package can't be read (\(explain(zip)))."
        case PackageProblem.noApp: return "The package has no app in its Payload folder."
        case PackageProblem.severalApps: return "The package must hold exactly one app in its Payload folder."
        case PackageProblem.info(let part): return "\(part)'s Info.plist is missing, unreadable or incomplete."
        case PackageProblem.executableMissing(let part): return "\(part)'s program is missing."
        case PackageProblem.identifier(let part): return "\(part) isn't named under the app, or shares a name with another part."
        case PackageProblem.changedWhileRead: return "The package changed while it was read."
        case PackageProblem.tooLarge: return "The package is too large."
        case PackageProblem.unreadable: return "The package can't be opened."
        case let zip as ZipProblem: return "\(zip)"
        default: return "\(error)"
        }
    }

    static func digest(_ url: URL) throws -> PackageDigest {
        do {
            let digest = try PackageInspection.digest(of: url)
            return PackageDigest(size: digest.size, sha256: digest.sha256)
        } catch { throw refuse(explain(error)) }
    }
}

extension ContainerEngine {
    /// The size and SHA-256 of a file.
    public static func digestOf(_ url: URL) throws -> PackageDigest { try digest(url) }

    /// The entitlements a program's code signature claims, or nil when it has none. Claims, not verification.
    public static func signedEntitlements(of program: URL) throws -> [String: Any]? {
        guard let blob = (try? CodeSignatureReader.claims(Data(contentsOf: program)))?.entitlements else { return nil }
        return try PropertyListSerialization.propertyList(from: blob, format: nil) as? [String: Any]
    }
}
