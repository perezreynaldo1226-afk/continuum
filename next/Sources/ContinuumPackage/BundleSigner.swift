// Signs an app bundle in place, the way codesign does, with Continuum's own writers: every nested framework and
// extension first, then the app. Each program gets a SHA-256 CodeDirectory (Info.plist and seal hashes, requirement,
// entitlements), its bundle gets a seal, and the CMS signature comes from the caller's key. Portable: the key is a
// closure, so on iOS it can be a keychain key the app holds.

import CryptoKit
import Foundation

public enum BundleSigner {
    public struct Problem: Error, Equatable, Sendable { public let reason: String }

    public struct Key {
        /// The signing certificate's DER first, then intermediates.
        public let certificates: [Data]
        /// The certificate's subject common name, for the designated requirement.
        public let certificateName: String
        public let team: String
        /// Signs bytes with the certificate's key (RSA PKCS #1 v1.5, SHA-256).
        public let sign: (Data) throws -> Data
        public init(certificates: [Data], certificateName: String, team: String, sign: @escaping (Data) throws -> Data) {
            self.certificates = certificates; self.certificateName = certificateName; self.team = team; self.sign = sign
        }
    }

    /// Signs the bundle at `bundle` and everything inside it. `entitlements`: bundle path relative to `bundle` ("" for
    /// the bundle itself) → entitlements plist; a bundle without an entry is signed with none (frameworks).
    /// Returns each signed bundle's CodeDirectory hash by relative path.
    @discardableResult
    public static func sign(bundle: URL, entitlements: [String: Data], key: Key, now: Date = Date()) throws -> [String: Data] {
        var cdhashes: [String: Data] = [:]
        try sign(bundle, path: "", entitlements: entitlements, key: key, now: now, into: &cdhashes)
        return cdhashes
    }

    static func sign(_ bundle: URL, path: String, entitlements: [String: Data], key: Key, now: Date, into cdhashes: inout [String: Data]) throws {
        let manager = FileManager.default
        // Nested bundles first: frameworks, then extensions, each fully signed before its parent is sealed.
        for folder in ["Frameworks", "PlugIns", "Extensions"] {
            let url = bundle.appendingPathComponent(folder)
            guard let items = try? manager.contentsOfDirectory(atPath: url.path) else { continue }
            for item in items.sorted() where item.hasSuffix(".framework") || item.hasSuffix(".appex") {
                let full = (path.isEmpty ? "" : path + "/") + folder + "/" + item
                try sign(url.appendingPathComponent(item), path: full, entitlements: entitlements, key: key, now: now, into: &cdhashes)
            }
            // Loose libraries are signed as programs and sealed as files.
            for item in items.sorted() where item.hasSuffix(".dylib") {
                let file = url.appendingPathComponent(item)
                let signed = try signProgram(try Data(contentsOf: file), identifier: String(item.dropLast(6)), entitlements: nil,
                                             infoPlist: nil, codeResources: nil, key: key, now: now).program
                try signed.write(to: file)
            }
        }
        let plist = try info(bundle)
        guard let executable = plist["CFBundleExecutable"] as? String, let identifier = plist["CFBundleIdentifier"] as? String,
              !executable.contains("/") else { throw Problem(reason: "\(path.isEmpty ? "the bundle" : path) has no program or identifier") }
        let signature = bundle.appendingPathComponent("_CodeSignature")
        try? manager.removeItem(at: signature)
        try manager.createDirectory(at: signature, withIntermediateDirectories: false)
        let seal = try ResourceSeal.build(bundle: bundle, executable: executable)
        try seal.write(to: signature.appendingPathComponent("CodeResources"))
        let programURL = bundle.appendingPathComponent(executable)
        let result = try signProgram(try Data(contentsOf: programURL), identifier: identifier, entitlements: entitlements[path],
                                     infoPlist: try Data(contentsOf: bundle.appendingPathComponent("Info.plist")), codeResources: seal,
                                     key: key, now: now)
        try result.program.write(to: programURL)
        cdhashes[path] = result.cdhash
    }

    /// Signs one thin 64-bit program. Returns the signed program and its CodeDirectory hash.
    public static func signProgram(_ program: Data, identifier: String, entitlements: Data?, infoPlist: Data?, codeResources: Data?,
                                   key: Key, now: Date = Date()) throws -> (program: Data, cdhash: Data) {
        guard let slices = try? CodeSignature.slices(program), slices.count == 1 else {
            throw Problem(reason: "\(identifier) isn't a single-architecture program (universal programs aren't signed yet)")
        }
        // Where the signature will start: at the existing one, or at the file's end rounded up to 16 bytes.
        let codeLimit = try CodeSignature.signatureRange(program)?.lowerBound ?? ((program.count + 15) & ~15)
        var blobs: [(UInt32, Data)] = [(2, Requirement.set(designated: Requirement.developer(identifier: identifier, certificateName: key.certificateName)))]
        var special: [Int: Data] = [2: CodeSignature.hash(blobs[0].1, .sha256)]
        if let infoPlist { special[1] = CodeSignature.hash(infoPlist, .sha256) }
        if let codeResources { special[3] = CodeSignature.hash(codeResources, .sha256) }
        var allowsDebugging = false
        if let entitlements {
            let xml = SignatureWriter.blob(SignatureWriter.entitlementsMagic, entitlements)
            let der = SignatureWriter.blob(SignatureWriter.derEntitlementsMagic, try SignatureWriter.derEntitlements(entitlements))
            blobs += [(5, xml), (7, der)]
            special[5] = CodeSignature.hash(xml, .sha256)
            special[7] = CodeSignature.hash(der, .sha256)
            allowsDebugging = ((try? PropertyListSerialization.propertyList(from: entitlements, format: nil)) as? [String: Any])?["get-task-allow"] as? Bool == true
        }
        var input = SignatureWriter.DirectoryInput(identifier: identifier, teamIdentifier: key.team, codeLimit: codeLimit)
        input.specialHashes = special
        let (textOffset, textSize, isMain) = try textSegment(program)
        input.execSegmentBase = textOffset
        input.execSegmentLimit = textSize
        input.execSegmentFlags = (isMain ? 0x1 : 0) | (isMain && allowsDebugging ? 0x10 : 0)
        // The reserve: every blob, the CodeDirectory (its size doesn't depend on the reserve), and room for the CMS.
        let directorySize = 88 + identifier.utf8.count + 1 + key.team.utf8.count + 1 + (special.keys.max() ?? 0) * 32
            + ((codeLimit + 4095) / 4096) * 32
        let estimate = 12 + 8 * (blobs.count + 2) + directorySize + blobs.reduce(0) { $0 + $1.1.count }
            + key.certificates.reduce(0) { $0 + $1.count } + 4096
        let reserve = (estimate + 15) & ~15
        let prepared = try SignatureWriter.prepare(program, reserve: reserve)
        let directory = try SignatureWriter.codeDirectory(input, program: prepared)
        let cms = try CMSSignature.build(directories: [directory], certificates: key.certificates, signingTime: now, sign: key.sign)
        let superBlob = SignatureWriter.superBlob([(0, directory)] + blobs.map { ($0.0, $0.1) } + [(0x10000, cms)])
        return (try SignatureWriter.finish(prepared, superBlob: superBlob, reserve: reserve), CMSSignature.cdhash(directory))
    }

    /// __TEXT's file offset and size, and whether the program is an executable (not a library).
    static func textSegment(_ program: Data) throws -> (UInt64, UInt64, Bool) {
        let commands = Int(program.u32(16))
        var at = 32
        for _ in 0..<commands {
            let command = program.u32(at), length = Int(program.u32(at + 4))
            guard length >= 8, at + length <= program.count else { break }
            if command == 0x19, length >= 72, program.subdata(in: (at + 8)..<(at + 24)) == Data("__TEXT".utf8) + Data(count: 10) {
                return (SignatureWriter.u64(program, at + 40), SignatureWriter.u64(program, at + 48), program.u32(12) == 2)
            }
            at += length
        }
        throw Problem(reason: "the program has no __TEXT segment")
    }

    static func info(_ bundle: URL) throws -> [String: Any] {
        guard let plist = (try? PropertyListSerialization.propertyList(from: Data(contentsOf: bundle.appendingPathComponent("Info.plist")), format: nil)) as? [String: Any] else {
            throw Problem(reason: "\(bundle.lastPathComponent) has no readable Info.plist")
        }
        return plist
    }
}
