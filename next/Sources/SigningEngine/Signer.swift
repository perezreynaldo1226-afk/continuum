// Full bundle signing on the Mac: each part signed inside-out with its own profile and entitlements, using a
// certificate whose key stays in the Mac's keychain. Then the result is read back and checked against the plan.
// Signing goes through Apple's codesign, behind `Tool` so the plan can be tested without any certificate.

import ContainerEngine
import ContinuumPackage
import CryptoKit
import ContinuumCore
import Foundation

public protocol Tool: Sendable {
    /// Runs a program and returns its exit status and standard output.
    func run(_ program: String, _ arguments: [String]) throws -> (status: Int32, output: Data)
    /// Pack a prepared Payload directory into a new archive without a shell.
    func packPayload(from root: URL, into package: URL) throws -> (status: Int32, output: Data)
}

public extension Tool {
    func packPayload(from root: URL, into package: URL) throws -> (status: Int32, output: Data) {
        throw EngineError(.signing, .unsupported, "This signing tool cannot pack a Payload archive.")
    }
}

#if os(macOS)
public struct SystemTool: Tool {
    public init() {}
    public func run(_ program: String, _ arguments: [String]) throws -> (status: Int32, output: Data) {
        try execute(program, arguments, directory: nil)
    }

    public func packPayload(from root: URL, into package: URL) throws -> (status: Int32, output: Data) {
        try execute("/usr/bin/zip", ["-q", "-r", "-X", package.path, "Payload"], directory: root)
    }

    private func execute(_ program: String, _ arguments: [String], directory: URL?) throws -> (status: Int32, output: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.currentDirectoryURL = directory
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }
}

#endif

public struct SignedPackage: Sendable {
    public let package: URL
    public let digest: PackageDigest
    public let parts: [PlannedPart]
}

#if os(macOS)
// Mac signing with codesign; signing on the iPhone needs its own signer.
extension SigningEngine {
    /// `identity`: the SHA-1 of the signing certificate in the keychain (as `security find-identity` lists it).
    /// `profiles`: installed identifier → profile. Every planned part needs one.
    /// `device`: the UDID the app is signed for; every profile must list it. `minimumValidity`: how long every profile
    /// must still be valid for.
    public func sign(_ prepared: PreparedBundle, report: PackageReport, identity: String, profiles: [String: Profile],
                     device: String, now: Date = Date(), minimumValidity: TimeInterval = 0,
                     into package: URL, tool: Tool = SystemTool(), entitlementPolicy: SigningEntitlementPolicy = .profileDefaults) throws -> SignedPackage {
        func refuse(_ why: String) -> EngineError { EngineError(.signing, .identity, why) }
        guard identity.count == 40, identity.allSatisfy(\.isHexDigit) else { throw refuse("The signing identity isn't a certificate hash.") }
        try entitlementPolicy.validate(parts: prepared.parts)
        try verifyPrepared(app: prepared.app, plan: prepared.parts)

        func sha1(_ der: Data) -> String { Insecure.SHA1.hash(data: der).map { String(format: "%02X", $0) }.joined() }
        // The certificate is the one the keychain identity names; the profiles must carry exactly it.
        guard let certificate = profiles.values.lazy.flatMap(\.certificates).first(where: { sha1($0) == identity.uppercased() }) else {
            throw refuse("No profile allows this certificate.")
        }
        var planned: [PlannedPart] = []
        for part in prepared.parts {
            guard let profile = profiles[part.installedIdentifier] else { throw refuse("No profile for \(part.installedIdentifier).") }
            let problems = profile.mismatches(signing: part.installedIdentifier, certificate: certificate, device: device,
                                              now: now, minimumValidity: minimumValidity)
            guard problems.isEmpty else {
                throw refuse("The profile for \(part.installedIdentifier) doesn't fit: \(problems.map(\.rawValue).joined(separator: ", ")).")
            }
            _ = try entitlementPolicy.entitlements(profile: profile, part: part)
            planned.append(PlannedPart(path: part.path, originalIdentifier: part.originalIdentifier,
                                       installedIdentifier: part.installedIdentifier, profile: profile.metadata))
        }
        let teams = Set(planned.compactMap { $0.profile?.team })
        guard teams.count == 1 else { throw refuse("The profiles are for \(teams.count) teams; they must all be one team's.") }

        // Every check passed: only now is anything written.
        let work = prepared.app.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("signing", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)

        // Inside-out: frameworks first (no entitlements of their own), then extensions, then the app.
        let frameworks = report.parts.filter { $0.kind == .framework }.map(\.path)
        let order = frameworks.map { ($0, nil as PlannedPart?) }
            + planned.filter { !$0.path.isEmpty }.map { ($0.path, $0 as PlannedPart?) }
            + planned.filter { $0.path.isEmpty }.map { ($0.path, $0 as PlannedPart?) }
        for (index, (path, part)) in order.enumerated() {
            let folder = path.isEmpty ? prepared.app : prepared.app.appendingPathComponent(path)
            var arguments = ["--force", "--sign", identity, "--timestamp=none", "--generate-entitlement-der"]
            if let part, let profile = profiles[part.installedIdentifier] {
                try profile.data.write(to: folder.appendingPathComponent("embedded.mobileprovision"))
                let file = work.appendingPathComponent("entitlements-\(index).plist")
                let entitlements = try entitlementPolicy.entitlements(profile: profile, part: part).mapValues(\.object)
                try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0).write(to: file)
                arguments += ["--entitlements", file.path]
            }
            let result = try tool.run("/usr/bin/codesign", arguments + [folder.path])
            guard result.status == 0 else { throw refuse("Signing \(path.isEmpty ? "the app" : path) failed (codesign \(result.status)).") }
        }
        try verifySigned(app: prepared.app, parts: planned, profiles: profiles, tool: tool, entitlementPolicy: entitlementPolicy)

        return try pack(prepared, parts: planned, into: package, tool: tool)
    }

    // The zip tool writes sizes into local headers when writing a seekable
    // archive. The shared reader intentionally refuses ditto's data descriptors.
    // Called only after signature readback; the Mac adapter independently unpacks
    // and verifies the signed archive again before retaining it.
    func pack(_ prepared: PreparedBundle, parts: [PlannedPart], into package: URL,
              tool: Tool = SystemTool()) throws -> SignedPackage {
        let payload = prepared.app.deletingLastPathComponent()
        guard payload.lastPathComponent == "Payload",
              package.isFileURL, !FileManager.default.fileExists(atPath: package.path) else {
            throw EngineError(.signing, .identity, "The signed app isn't in a Payload folder, or the package already exists.")
        }
        let packed = try tool.packPayload(from: payload.deletingLastPathComponent(), into: package)
        guard packed.status == 0 else {
            throw EngineError(.signing, .identity, "The signed app couldn't be packed.")
        }
        let digest = try ContainerEngine.digestOf(package)
        return SignedPackage(package: package, digest: digest, parts: parts)
    }

    /// Reads the signed app back: codesign's own strict check, then each part's identifier, profile and entitlements
    /// against the plan.
    public func verifySigned(app: URL, parts: [PlannedPart], profiles: [String: Profile], tool: Tool = SystemTool(), entitlementPolicy: SigningEntitlementPolicy = .profileDefaults) throws {
        try entitlementPolicy.validate(parts: parts)
        func fail(_ why: String) -> EngineError { EngineError(.signing, .identity, "The signed app doesn't check out: \(why).") }
        let strict = try tool.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        guard strict.status == 0 else { throw fail("codesign --verify reported \(strict.status)") }
        for part in parts {
            let folder = part.path.isEmpty ? app : app.appendingPathComponent(part.path)
            let name = part.path.isEmpty ? "the app" : part.path
            guard let profile = profiles[part.installedIdentifier],
                  (try? Data(contentsOf: folder.appendingPathComponent("embedded.mobileprovision"))) == profile.data else {
                throw fail("\(name) doesn't carry its profile")
            }
            let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: folder.appendingPathComponent("Info.plist")),
                                                                  format: nil) as? [String: Any]
            guard info?["CFBundleIdentifier"] as? String == part.installedIdentifier,
                  let executable = info?["CFBundleExecutable"] as? String else { throw fail("\(name) has the wrong identifier") }
            guard let signed = try ContainerEngine.signedEntitlements(of: folder.appendingPathComponent(executable)) else {
                throw fail("\(name) has no entitlements in its signature")
            }
            let expected = try entitlementPolicy.entitlements(profile: profile, part: part)
            guard (try? signed.mapValues { try PlistValue($0) }) == expected else { throw fail("\(name)'s entitlements aren't the profile's") }
        }
    }
}
#endif
