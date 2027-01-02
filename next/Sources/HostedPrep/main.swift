// continuum-host-prep: makes an app package ready to run inside Continuum on the iPhone, signed on this Mac with a
// signing identity from the keychain (its key never leaves the keychain). Nothing is installed or sent anywhere.
//
//   swift run continuum-host-prep <app.ipa> <new-output.ipa> <certificate SHA-1> <team ID>
//
// The SHA-1 is the one `security find-identity -v -p codesigning` lists for the Apple Development certificate.

import ContainerEngine
import ContinuumCore
import Foundation
import SigningEngine

let arguments = CommandLine.arguments.dropFirst()
guard arguments.count == 4 else {
    FileHandle.standardError.write(Data("Usage: continuum-host-prep <app.ipa> <new-output.ipa> <certificate SHA-1> <team ID>\n".utf8))
    exit(2)
}
let values = Array(arguments)
let input = URL(fileURLWithPath: values[0]), output = URL(fileURLWithPath: values[1])
do {
    let key = try KeychainSigningKey.find(sha1: values[2], team: values[3])
    let work = FileManager.default.temporaryDirectory.appendingPathComponent("continuum-host-prep-\(UUID().uuidString)")
    let report = try HostedPackaging.prepare(input, into: output, key: key, work: work)
    print("Ready for hosting: \(report.name) \(report.app.version ?? "?") (\(report.app.identifier))")
    print("Package: \(output.path)")
    print("SHA-256: \(report.digest.sha256)")
} catch let error as EngineError {
    FileHandle.standardError.write(Data("Not prepared: \(error.message)\n".utf8))
    exit(1)
} catch {
    FileHandle.standardError.write(Data("Not prepared: \(error)\n".utf8))
    exit(1)
}
