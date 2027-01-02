// continuum-sign: signs an app package on this Mac for one iPhone, with a signing identity from the keychain (its key
// never leaves the keychain) and that app's provisioning profile. Nothing is installed or sent anywhere.
//
//   swift run continuum-sign <app.ipa> <new-output.ipa> <certificate SHA-1> <profile.mobileprovision>
//
// The profile must be for exactly the installed identifier the app gets (<identifier>.<TEAM>), list exactly one
// device (the one it is signed for), and include the certificate. Apps with extensions need one profile each, which
// this command doesn't take yet: it refuses them.

import ContainerEngine
import ContinuumCore
import Foundation
import SigningEngine

let values = Array(CommandLine.arguments.dropFirst())
guard values.count == 4 else {
    FileHandle.standardError.write(Data("Usage: continuum-sign <app.ipa> <new-output.ipa> <certificate SHA-1> <profile.mobileprovision>\n".utf8))
    exit(2)
}
let input = URL(fileURLWithPath: values[0]), output = URL(fileURLWithPath: values[1])
let work = FileManager.default.temporaryDirectory.appendingPathComponent("continuum-sign-\(UUID().uuidString)")
defer { try? FileManager.default.removeItem(at: work) }
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("Not signed: \(message)\n".utf8))
    exit(1)
}
do {
    guard !FileManager.default.fileExists(atPath: output.path) else { fail("\(output.path) already exists.") }
    let file = try Data(contentsOf: URL(fileURLWithPath: values[3]))
    let profile = try Profile(plist: Profile.decode(file), file: file)
    guard profile.devices.count == 1, let device = profile.devices.first else { fail("the profile must list exactly one device.") }
    let report = try ContainerEngine().inspect(input)
    let plan = try SigningEngine().plan(report, team: profile.metadata.team, existing: [:])
    guard plan.count == 1, let part = plan.first else { fail("apps with extensions need a profile for each part; not supported here yet.") }
    guard profile.covers(part.installedIdentifier) else {
        fail("the profile is for \(profile.identifier), but the app would be installed as \(part.installedIdentifier).")
    }
    let key = try KeychainSigningKey.find(sha1: values[2], team: profile.metadata.team)
    let unpacked = try ContainerEngine().unpack(input, report: report, into: work.appendingPathComponent("stage"))
    let prepared = try SigningEngine().prepare(app: unpacked, report: report, plan: plan)
    let profiles = [part.installedIdentifier: profile]
    let signed = try SigningEngine().sign(prepared, report: report, key: key, profiles: profiles, device: device)
    try SigningEngine().verifySigned(app: prepared.app, report: report, parts: signed, profiles: profiles,
                                     certificate: key.certificates[0])
    let package = try SigningEngine().pack(prepared, parts: signed, into: output)
    print("Signed: \(report.name) \(report.app.version ?? "?") as \(part.installedIdentifier)")
    print("Profile expires: \(profile.metadata.expiresAt)")
    print("Package: \(output.path)")
    print("SHA-256: \(package.digest.sha256)")
} catch let error as EngineError {
    fail(error.message)
} catch {
    fail("\(error)")
}
