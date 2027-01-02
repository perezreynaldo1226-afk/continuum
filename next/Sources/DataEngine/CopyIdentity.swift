// Adapted from qualification/phase4/UpdatePlan.swift and UpdateRelease.swift at 418dacb9c9dec6667afd6308ca5df4262f7fd30e:
// only what backup and export use. The old five fixed roles are gone: a bundle is named by its path in the app
// ("" is the app itself), so any app's copy can own a backup. Backup reads only team, host identifier and sequence.

import Foundation

struct InstalledBundle: Codable, Equatable {
    /// Where the bundle is inside the app: "" for the app itself, "PlugIns/Share.appex" for an extension.
    let path: String
    let identifier: String
    let appGroups: Set<String>
    // Signed with the app's own profile, so it needs no App ID of its own.
    let usesHostProfile: Bool
}

// Everything that tells one installed copy from another.
struct CopyIdentity: Codable, Equatable {
    let sequence: Int
    let version: String
    let build: String
    let team: String
    let bundles: [InstalledBundle]

    init(sequence: Int, version: String, build: String, team: String, bundles: [InstalledBundle]) {
        self.sequence = sequence
        self.version = version
        self.build = build
        self.team = team
        self.bundles = bundles.sorted { $0.path < $1.path }
    }

    var hostIdentifier: String? { bundles.first { $0.path.isEmpty }?.identifier }
}

enum UpdatePackage {
    /// One safe path component (from UpdateRelease.swift's UpdatePackage.isSafe, unchanged).
    static func isSafe(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".." && component.utf8.count <= 255
            && !component.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || $0 == "/" || $0 == "\\" || $0 == ":" }
    }
}

/// Lowercase hex of a digest (from UpdateRelease.swift's updateHex, unchanged).
func updateHex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
    digest.map { String(format: "%02x", $0) }.joined()
}
