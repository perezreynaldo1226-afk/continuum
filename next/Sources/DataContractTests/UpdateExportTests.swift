// From qualification/phase4/UpdateExportTests.swift at 418dacb9c9dec6667afd6308ca5df4262f7fd30e, unchanged.
import CryptoKit
import Foundation
@testable import DataEngine

extension UpdateContractTests {
    static let password = "correct h\u{F6}rse battery"
    // Made by another program (Python), so that version 1 stays what it is.
    static let exported = "Q1ROTUVYUAEACSfAAAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh9PuwDqU1o/jR1TPgLvkeob4S5FRnZyIKmiZ0irQR+eBnZV2Yc32BWm1wRvEyjOUP0CUITvY9uOmwljLwo5AbpK7NLaChjwZJeZxIttMldcRbcEWljltfG5wP/6IrV+64cNjeKrVNJAKTmxQ5lCT4y5MvOpatVwgfcKNu9q+kC/h8tuDZmoilHJhQY+20o5WtgF5VyneMl23f+TGfjA5yexrSHyVRR/zoiX65ArEKCe2+1X6xaDjcbHlTMM0h0FWz0F34AOc+TUzMu+FcfoT8FE6L01rOh1hISGTS5wF2vcoKzuq+0LgxjroTz6do5LRa9AxDKmecwwvJqsEnyBBf3qN4HmYS1uNsk4JKiy2YnsJq0FcPkfu+9Q/vHFOASb2S+SaglXNvQ3eyndTJfITof4u/ajzuSGrZYbJ9luxufY/MTamDNNMiFH9EIPKFI6EqJ9Gi3gMhQbI7AiGeCvmb9lGZAZEbvWtagiFKM4kp2Cp50BWhbUr1qULl4qv98vkb1raHoS1boNTDP1xlWlYdszK6ZbMrLjrKSG7hFoH3hk9a1HKBY5JaJuSmYEWngBCGs="

    // The real one takes long on purpose. The same answers are used again.
    static var keysMade: [String: SymmetricKey] = [:]
    static func quick(_ password: String, _ salt: Data, _ rounds: Int) throws -> SymmetricKey {
        let name = "\(password) \(updateHex(salt)) \(rounds)"
        if let key = keysMade[name] { return key }
        keysMade[name] = SymmetricKey(data: SHA256.hash(data: Data(name.utf8)).withUnsafeBytes { Data($0) })
        return keysMade[name]!
    }

    static func exports() throws {
        let manager = FileManager.default
        struct Stopped: Error {}
        let all = Set(UpdateExport.Confirmation.allCases)
        // PBKDF2-HMAC-SHA256 from RFC 7914, first half.
        try require(UpdateExport.derive("passwd", salt: Data("salt".utf8), rounds: 1).withUnsafeBytes { updateHex(Data($0)) }
                    == "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc", "known key")
        try require(UpdateExport.rounds.contains(UpdateExport.calibratedRounds()), "rounds in range")
        do {
            let place = try folder(), file = place.appendingPathComponent("e"), copy = place.appendingPathComponent("copy")
            try Data(base64Encoded: exported)!.write(to: file)
            // The same letter typed in two parts.
            let receipt = try UpdateExport.open(file, into: copy, password: "correct ho\u{308}rse battery", available: plenty)
            try require(receipt.id.uuidString == "11111111-2222-3333-4444-555555555555" && Data(contentsOf: copy.appendingPathComponent("data/Data/file")) == Data("save".utf8), "made elsewhere")
        }

        // Enough for four pieces.
        func world() throws -> URL {
            let root = try ready()
            var state: UInt64 = 7
            let noise = Data((0..<3_300_000).map { _ in state = state &* 6364136223846793005 &+ 1442695040888963407; return UInt8(truncatingIfNeeded: state >> 40) })
            try noise.write(to: root.appendingPathComponent("live/Data/A/noise"))
            _ = try back(root)
            return root
        }
        func make(_ root: URL, _ name: String = "export", _ word: String = password, _ confirmed: Set<UpdateExport.Confirmation> = all, available: Int = plenty,
                  step: @escaping () throws -> Void = {}) throws -> BackupReceipt {
            try UpdateExport.create(root.appendingPathComponent("backup"), to: root.appendingPathComponent(name), password: word, confirmed: confirmed, available: available,
                                    rounds: 600_000, derive: quick, step: step)
        }
        func take(_ file: URL, _ target: URL, _ word: String = password, available: Int = plenty, step: @escaping () throws -> Void = {}) throws -> BackupReceipt {
            try UpdateExport.open(file, into: target, password: word, available: available, derive: quick, step: step)
        }
        func names(_ url: URL) throws -> Set<String> { Set(try manager.contentsOfDirectory(atPath: url.path)) }

        let root = try world(), start = try names(root), file = root.appendingPathComponent("export")
        let receipt = try make(root), sealed = try Data(contentsOf: file)
        try require(names(root) == start.union(["export"]), "only the export is new")
        try require(receipt == UpdateBackup.verify(root.appendingPathComponent("backup")).receipt, "names the backup")
        var info = stat()
        try require(stat(file.path, &info) == 0 && info.st_mode & 0o777 == 0o600, "private file")
        for text in ["save.db", "TEAM123456", "backup", "oldoldold", "sha256"] { try require(sealed.range(of: Data(text.utf8)) == nil, "\(text) cannot be read") }
        _ = try make(root, "again")
        let again = try Data(contentsOf: root.appendingPathComponent("again"))
        try require(again.count == sealed.count && again[12..<44] != sealed[12..<44] && again.suffix(1000) != sealed.suffix(1000), "a new salt and key every time")

        // Into an empty app.
        let place = try folder(), copy = place.appendingPathComponent("backup")
        try require(take(file, copy) == receipt && UpdateBackup.verify(copy).receipt == receipt && names(place) == ["backup"], "the same backup again")
        try rejects(UpdateExportError.exists, "onto another backup") { _ = try take(file, copy) { throw Stopped() } }
        try manager.createDirectory(at: place.appendingPathComponent("live"), withIntermediateDirectories: false)
        try manager.createDirectory(at: place.appendingPathComponent("restore"), withIntermediateDirectories: false)
        try begin(UpdateRestore(folder: place.appendingPathComponent("restore"), live: live(place)), place)
        try require(Data(contentsOf: place.appendingPathComponent("live/Data/A/Documents/save.db")) == Data("old".utf8), "and it can be restored")

        // Refused before anything is written.
        try rejects(UpdateExportError.notConfirmed, "without asking") { _ = try make(root, "x", password, [.mayHoldPersonalData]) }
        for word in ["", "elevenchars", String(repeating: "x", count: 1025)] { try rejects(UpdateExportError.weakPassword, "password") { _ = try make(root, "x", word) } }
        try rejects(UpdateExportError.notEnoughSpace, "full") { _ = try make(root, "x", available: UpdateBackup.spareBytes + 3_300_000) }
        try rejects(UpdateExportError.exists, "over another file") { _ = try make(root) { throw Stopped() } }
        try manager.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "nowhere")
        try rejects(UpdateExportError.exists, "over a link") { _ = try make(root, "link") }
        try manager.removeItem(at: root.appendingPathComponent("link"))
        try require(names(root) == start.union(["export", "again"]) && Data(contentsOf: file) == sealed, "nothing changed")

        // Every change is noticed, and nothing is left behind.
        func refuses(_ error: UpdateExportError, _ name: String, _ data: Data, _ word: String = password) throws {
            let place = try folder(), file = place.appendingPathComponent("e")
            try data.write(to: file)
            try rejects(error, name) { _ = try take(file, place.appendingPathComponent("copy"), word) }
            try require(names(place) == ["e"], name + ": nothing left")
        }
        func flipped(_ index: Int, _ bit: UInt8 = 1) -> Data { var data = sealed; data[index] ^= bit; return data }
        let head = 44, piece = (1 << 20) + 16, body = sealed.count - head, count = (body + piece - 1) / piece
        try require(count == 4, "four pieces")
        func part(_ index: Int, _ data: Data = sealed) -> Data { data[(head + index * piece)..<min(head + (index + 1) * piece, data.count)] }
        try refuses(.wrongPassword, "wrong password", sealed, "correct horse battery")
        try refuses(.notAnExport, "another file", flipped(0))
        try refuses(.notAnExport, "empty", Data())
        try refuses(.unsupportedVersion, "newer version", flipped(7, 3))
        for (rounds, name) in [(599_999, "too few rounds"), (10_000_001, "too many rounds"), (0xFFFF_FFFF, "endless rounds")] {
            try refuses(.damaged, name, UpdateExport.header(salt: sealed[12..<44], rounds: rounds) + sealed.dropFirst(44))
        }
        try refuses(.wrongPassword, "other rounds", UpdateExport.header(salt: sealed[12..<44], rounds: 600_001) + sealed.dropFirst(44))
        try refuses(.wrongPassword, "other salt", flipped(20))
        for index in 0..<count {
            let error: UpdateExportError = index == 0 ? .wrongPassword : .damaged
            try refuses(error, "piece \(index) changed", flipped(head + index * piece + 100))
            try refuses(error, "seal \(index) changed", flipped(head + index * piece + part(index).count - 1))
            try refuses(index == 0 ? .damaged : index == 1 ? .wrongPassword : .damaged, "ends after \(index)", sealed.prefix(head + index * piece))
            try refuses(index == 0 ? .wrongPassword : .damaged, "ends inside \(index)", sealed.prefix(head + index * piece + 1000))
            try refuses(.damaged, "only a seal after \(index)", sealed.prefix(head + index * piece + 16))
        }
        let front = sealed.prefix(head)
        try refuses(.damaged, "swapped", front + part(0) + part(2) + part(1) + part(3))
        try refuses(.damaged, "left out", front + part(0) + part(2) + part(3))
        try refuses(.damaged, "twice", front + part(0) + part(1) + part(1) + part(2) + part(3))
        try refuses(.damaged, "last one twice", sealed + part(3))
        try refuses(.damaged, "longer", sealed + Data([0]))
        try refuses(.damaged, "part of another export", front + part(0) + part(1) + part(2, again) + part(3))
        do {
            let place = try folder(), link = place.appendingPathComponent("link")
            try manager.createSymbolicLink(at: link, withDestinationURL: file)
            try rejects(UpdateExportError.unreadable, "through a link") { _ = try take(link, place.appendingPathComponent("copy")) }
            try rejects(UpdateExportError.notEnoughSpace, "no space to import") { _ = try take(file, place.appendingPathComponent("copy"), available: UpdateBackup.spareBytes + 3_300_000) }
            try require(names(place) == ["link"], "nothing written")
        }

        // Made with the right password, but not by this app.
        func forged(_ items: [UpdateBackup.Item], _ content: Data = Data(), length: UInt64? = nil, sources: [String] = ["Data"]) throws -> Data {
            let list = try JSONEncoder().encode(UpdateBackup(schema: 1, id: UUID(), createdAt: now, owner: identity(11), sources: sources, items: items, skipped: []))
            let head = UpdateExport.header(salt: Data(repeating: 1, count: 32), rounds: 600_000), size = length ?? UInt64(list.count)
            var out = Data()
            var writer = try UpdateExport.Writer(key: quick(password, Data(repeating: 1, count: 32), 600_000), header: head) { out.append($0) }
            try writer.append(Data((0..<8).map { UInt8(truncatingIfNeeded: size >> UInt64(56 - 8 * $0)) }) + list + content)
            try writer.finish()
            return out
        }
        do {
            // Every piece has a nonce of its own, or equal pieces would look the same.
            let key = try quick(password, Data(count: 32), 600_000), head = UpdateExport.header(salt: Data(count: 32), rounds: 600_000)
            var out: [Data] = []
            var writer = try UpdateExport.Writer(key: key, header: head) { out.append($0) }
            try writer.append(Data(count: 3 << 20))
            try writer.finish()
            try require(out.count == 4 && Set(out).count == 4, "equal pieces look different")
            for (index, last) in [(0, 0), (1, 0), (2, 1)] as [(UInt8, UInt8)] {
                let nonce = try AES.GCM.Nonce(data: Data([0, 0, 0, 0, 0, 0, 0, index, 0, 0, 0, last])), sealed = out[Int(index) + 1]
                let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
                try require(AES.GCM.open(box, using: key, authenticating: head) == Data(count: 1 << 20), "piece \(index) as described")
            }
        }
        func entry(_ path: String, _ text: String? = nil, size: Int? = nil) -> UpdateBackup.Item {
            .init(path: path, kind: text == nil ? .folder : .file, size: size ?? text?.utf8.count ?? 0, sha256: text.map { updateHex(SHA256.hash(data: Data($0.utf8))) } ?? "", mode: 0o700)
        }
        let data = entry("Data"), x = Data("x".utf8)
        do {
            let place = try folder()
            try forged([data, entry("Data/f", "x")], x).write(to: place.appendingPathComponent("e"))
            _ = try take(place.appendingPathComponent("e"), place.appendingPathComponent("copy"))
        }
        try refuses(.damaged, "other content", forged([data, entry("Data/f", "x")], Data("y".utf8)))
        try refuses(.damaged, "too much content", forged([data, entry("Data/f", "x")], x + x))
        try refuses(.damaged, "too little content", forged([data, entry("Data/f", "x")]))
        try refuses(.damaged, "sizes that overflow", forged([data, entry("Data/f", "x", size: Int.max), entry("Data/g", "x", size: Int.max), entry("Data/h", "x", size: 3)], x))
        try refuses(.damaged, "folder with a size", forged([data, entry("Data/d", nil, size: 1)], x))
        try refuses(.damaged, "endless list", forged([data], length: UInt64.max))
        try refuses(.damaged, "list longer than the file", forged([data], length: 1 << 20))
        func refusesList(_ error: UpdateBackupError, _ name: String, _ items: [UpdateBackup.Item], sources: [String] = ["Data"]) throws {
            let place = try folder(), file = place.appendingPathComponent("e")
            try forged(items, x, sources: sources).write(to: file)
            try rejects(error, name) { _ = try take(file, place.appendingPathComponent("copy")) }
            try require(names(place) == ["e"], name + ": nothing left")
        }
        for path in ["Data/../../f", "../f", "/f", "Data//f", "Data/..\0", "Other/f"] { try refusesList(.damaged("list"), "path \(path)", [data, entry(path, "x")]) }
        try refusesList(.damaged("list"), "source outside", [entry(".."), entry("../f", "x")], sources: [".."])
        try refusesList(.unexpected("Data/a.p12"), "a certificate", [data, entry("Data/a.p12", "x")])
        try refusesList(.unexpected("Data/PairingFile.plist"), "a pairing folder", [data, entry("Data/PairingFile.plist"), entry("Data/PairingFile.plist/f", "x")])

        // Stopped anywhere: no name, no usable part, and the next try works.
        func interrupted(_ name: String, _ inside: @escaping () throws -> Set<String>, _ run: (@escaping () throws -> Void) throws -> Void, _ check: @escaping () throws -> Void) throws -> Int {
            let before = try inside()
            var stop = 0
            while true {
                var steps = 0, done = false
                do {
                    try run {
                        // What a crash would leave here.
                        try check()
                        if steps == stop { throw Stopped() }
                        steps += 1
                    }
                    done = true
                } catch is Stopped {}
                if done { return stop }
                try require(inside() == before, "\(name) \(stop): cleaned up")
                stop += 1
            }
        }
        do {
            let target = root.appendingPathComponent("new"), partial = root.appendingPathComponent("new.partial"), backup = root.appendingPathComponent("backup")
            var last = 0
            let steps = try interrupted("export", { try names(root) }, { _ = try make(root, "new", step: $0) }) {
                try require(!manager.fileExists(atPath: target.path), "no name yet")
                last = max(last, try Data(contentsOf: partial).count)
            }
            // Header, four pieces, the same four read back, and the name.
            try require(steps == 10 && last == sealed.count, "stopped at every step: \(steps)")
            _ = try UpdateBackup.verify(backup)
            // A real crash cleans up nothing.
            try sealed.prefix(2_000_000).write(to: root.appendingPathComponent("late.partial"))
            _ = try make(root, "late")
            try require(!names(root).contains("late.partial") && take(root.appendingPathComponent("late"), folder().appendingPathComponent("copy")) == receipt, "after a crash")
            // Somebody else takes the name.
            try rejects(UpdateExportError.exists, "name taken meanwhile") {
                _ = try make(root, "race") { try Data("mine".utf8).write(to: root.appendingPathComponent("race")) }
            }
            try require(Data(contentsOf: root.appendingPathComponent("race")) == Data("mine".utf8) && !names(root).contains("race.partial"), "and keeps it")
            // Damaged on disk before it was read back.
            var steps2 = 0
            try rejects(UpdateExportError.damaged, "damaged while writing") {
                _ = try make(root, "bad") {
                    steps2 += 1
                    guard steps2 == 6 else { return }
                    let handle = try FileHandle(forUpdating: root.appendingPathComponent("bad.partial"))
                    try handle.seek(toOffset: 2_500_000)
                    try handle.write(contentsOf: Data("damage".utf8))
                    try handle.close()
                }
            }
            try require(!names(root).contains("bad") && !names(root).contains("bad.partial"), "not kept")
        }
        do {
            let place = try folder(), target = place.appendingPathComponent("copy")
            let steps = try interrupted("import", { try names(place) }, { _ = try take(file, target, step: $0) }) {
                try require(!manager.fileExists(atPath: target.path), "no backup yet")
            }
            try require(steps == 5, "import stopped at every step: \(steps)")
            let left = place.appendingPathComponent("late.partial")
            try write("half", left.appendingPathComponent("data/Data/f"))
            _ = try take(file, place.appendingPathComponent("late"))
            try require(names(place) == ["copy", "late"], "after a crash")
        }

        // A backup that is not whole is never exported.
        func refusesBackup(_ name: String, _ error: UpdateBackupError, _ change: @escaping (URL) throws -> Void, during: Bool = false) throws {
            let root = try world(), noise = root.appendingPathComponent("backup/data/Data/A/noise")
            var steps = 0
            if !during { try change(noise) }
            try rejects(error, name) {
                _ = try make(root) {
                    steps += 1
                    if during, steps == 2 { try change(noise) }
                }
            }
            try require(!names(root).contains("export") && !names(root).contains("export.partial"), name + ": nothing left")
        }
        func shorten(_ url: URL) throws { try require(truncate(url.path, 3_000_000) == 0, "shorter") }
        try refusesBackup("damaged backup", .damaged("Data/A/noise"), shorten)
        try refusesBackup("damaged while exporting", .changedWhileCopying("Data/A/noise"), shorten, during: true)
        print("PASS: encrypted export")
    }
}
