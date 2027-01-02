// From qualification/phase4/UpdateExport.swift at 418dacb9c9dec6667afd6308ca5df4262f7fd30e (our own update work, #37 and later), unchanged.
import CommonCrypto
import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#endif

enum UpdateExportError: Error, Equatable {
    case notConfirmed, weakPassword, exists, unreadable, notEnoughSpace
    case notAnExport, unsupportedVersion, damaged
    // Or the very start of the file is damaged. The two look the same.
    case wrongPassword
}

// One encrypted file with everything in a verified backup, which may leave the
// app's storage and outlive the app. Importing it gives the same backup again,
// and changes no live data. `UpdateRestore` does that later, with its own checks.
//
// Version 1: "CTNMEXP", the version, the PBKDF2 rounds (4 bytes) and the salt
// (32 bytes). Then the content in pieces of 1 MiB, each sealed with AES-256-GCM.
// The nonce is the number of the piece and a mark on the last one, so pieces
// cannot be moved, left out or added. Everything before them is authenticated
// with each piece. The key belongs to this file only, because the salt is new.
// The content is the length of the backup list (8 bytes), the list, and then
// every file in the order of the list. Numbers have the highest byte first.
enum UpdateExport {
    // The user has to agree to all of them.
    enum Confirmation: CaseIterable {
        // Certificates, pairing files, the Keychain and accounts of this app are
        // left out. What other apps saved is in it, and that can be anything.
        case mayHoldPersonalData
        case passwordCannotBeRecovered
    }

    static let magic = Data("CTNMEXP".utf8), version: UInt8 = 1
    static let headerBytes = 44, pieceBytes = 1 << 20, tagBytes = 16
    static let rounds = 600_000...10_000_000
    static let minPasswordLength = 12, maxPasswordBytes = 1024

    typealias Derive = (String, Data, Int) throws -> SymmetricKey

    // MARK: Password

    // The same text can be typed in more than one way.
    private static func bytes(of password: String) -> [CChar] { password.precomposedStringWithCanonicalMapping.utf8.map { CChar(bitPattern: $0) } }

    static func derive(_ password: String, salt: Data, rounds: Int) throws -> SymmetricKey {
        let password = bytes(of: password)
        var key = [UInt8](repeating: 0, count: 32)
        let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.count, [UInt8](salt), salt.count,
                                          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(rounds), &key, key.count)
        guard Int(status) == kCCSuccess else { throw UpdateExportError.unreadable }
        return SymmetricKey(data: key)
    }

    // About half a second on this device, but never less than the minimum.
    static func calibratedRounds() -> Int {
        let measured = CCCalibratePBKDF(CCPBKDFAlgorithm(kCCPBKDF2), minPasswordLength, 32, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 32, 500)
        return min(max(Int(measured), rounds.lowerBound), 5_000_000)
    }

    // MARK: Pieces

    private static func number(_ value: UInt64) -> Data { Data((0..<8).map { UInt8(truncatingIfNeeded: value >> UInt64(56 - 8 * $0)) }) }

    private static func nonce(_ index: Int, isLast: Bool) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: number(UInt64(index)) + Data([0, 0, 0, isLast ? 1 : 0]))
    }

    static func header(salt: Data, rounds: Int) -> Data { magic + Data([version]) + number(UInt64(rounds)).suffix(4) + salt }

    struct Writer {
        let key: SymmetricKey, header: Data
        let write: (Data) throws -> Void
        private var waiting = Data(), index = 0

        init(key: SymmetricKey, header: Data, write: @escaping (Data) throws -> Void) throws {
            self.key = key
            self.header = header
            self.write = write
            try write(header)
        }

        mutating func append(_ data: Data) throws {
            waiting.append(data)
            // One piece always waits, because only `finish` knows the last one.
            while waiting.count > pieceBytes {
                try seal(Data(waiting.prefix(pieceBytes)), isLast: false)
                waiting = Data(waiting.dropFirst(pieceBytes))
            }
        }
        mutating func finish() throws { try seal(waiting, isLast: true) }

        private mutating func seal(_ piece: Data, isLast: Bool) throws {
            let box = try AES.GCM.seal(piece, using: key, nonce: nonce(index, isLast: isLast), authenticating: header)
            index += 1
            try write(box.ciphertext + box.tag)
        }
    }

    // Gives back only what was checked, and in order.
    private final class Reader {
        private let fd: Int32, header: Data, key: SymmetricKey, size: Int
        private var index = 0, piece = Data()
        private(set) var remaining: Int
        private let step: () throws -> Void

        init(_ url: URL, password: String, derive: Derive, step: @escaping () throws -> Void) throws {
            fd = Foundation.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw UpdateExportError.unreadable }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { close(fd); throw UpdateExportError.unreadable }
            do {
                header = try Self.read(fd, headerBytes, at: 0)
                guard header.prefix(magic.count) == magic else { throw UpdateExportError.notAnExport }
                guard header[magic.count] == version else { throw UpdateExportError.unsupportedVersion }
                // Checked before it is used: a huge number would never end.
                let count = header[8..<12].reduce(0) { $0 << 8 | Int($1) }
                guard rounds.contains(count) else { throw UpdateExportError.damaged }
                size = Int(info.st_size) - headerBytes
                let pieces = (size + pieceBytes + tagBytes - 1) / (pieceBytes + tagBytes)
                remaining = size - pieces * tagBytes
                guard size > tagBytes, remaining > 0 else { throw UpdateExportError.damaged }
                key = try derive(password, header.suffix(32), count)
                self.step = step
            } catch { close(fd); throw error }
        }
        deinit { close(fd) }

        private static func read(_ fd: Int32, _ count: Int, at offset: Int) throws -> Data {
            var data = Data(count: count), done = 0
            try data.withUnsafeMutableBytes { buffer in
                while done < count {
                    let got = pread(fd, buffer.baseAddress! + done, count - done, off_t(offset + done))
                    if got < 0, errno == EINTR { continue }
                    guard got >= 0 else { throw UpdateExportError.unreadable }
                    guard got > 0 else { throw offset == 0 ? UpdateExportError.notAnExport : UpdateExportError.damaged }
                    done += got
                }
            }
            return data
        }

        // At most `count` bytes, and at least one.
        func next(_ count: Int) throws -> Data {
            guard count > 0, remaining > 0 else { throw UpdateExportError.damaged }
            if piece.isEmpty {
                try step()
                let start = index * (pieceBytes + tagBytes), length = min(size - start, pieceBytes + tagBytes)
                guard length > tagBytes else { throw UpdateExportError.damaged }
                let sealed = try Self.read(fd, length, at: headerBytes + start)
                do {
                    let box = try AES.GCM.SealedBox(nonce: nonce(index, isLast: start + length == size), ciphertext: sealed.dropLast(tagBytes), tag: sealed.suffix(tagBytes))
                    piece = try AES.GCM.open(box, using: key, authenticating: header)
                } catch { throw index == 0 ? UpdateExportError.wrongPassword : UpdateExportError.damaged }
                index += 1
            }
            let part = Data(piece.prefix(count))
            piece = Data(piece.dropFirst(part.count))
            remaining -= part.count
            return part
        }
        func all(_ count: Int) throws -> Data {
            guard count <= remaining else { throw UpdateExportError.damaged }
            var data = Data()
            while data.count < count { data.append(try next(count - data.count)) }
            return data
        }
    }

    // Reads the list, and then hands over every file. Checks each of them.
    private static func read(_ reader: Reader, list: (UpdateBackup, Data) throws -> Void, file: (UpdateBackup.Item, () throws -> Data?) throws -> Void) throws {
        let length = try reader.all(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard length <= UInt64(UpdateBackup.maxListBytes) else { throw UpdateExportError.damaged }
        let bytes = try reader.all(Int(length))
        let backup = try UpdateBackup.decode(bytes)
        try refuseSecrets(backup)
        guard let total = total(backup), total == reader.remaining else { throw UpdateExportError.damaged }
        try list(backup, bytes)
        for item in backup.items where item.kind == .file {
            var left = item.size, hash = SHA256()
            try file(item) {
                guard left > 0 else { return nil }
                let part = try reader.next(left)
                left -= part.count
                hash.update(data: part)
                return part
            }
            guard left == 0, updateHex(hash.finalize()) == item.sha256 else { throw UpdateExportError.damaged }
        }
    }

    private static func total(_ backup: UpdateBackup) -> Int? {
        var total = 0
        for item in backup.items {
            let (sum, overflow) = total.addingReportingOverflow(item.size)
            guard !overflow, item.kind == .file || item.size == 0 else { return nil }
            total = sum
        }
        return total
    }
    private static func refuseSecrets(_ backup: UpdateBackup) throws {
        if let item = backup.items.first(where: { $0.path.split(separator: "/").contains { UpdateBackup.isSecret(String($0)) } }) { throw UpdateBackupError.unexpected(item.path) }
    }

    // MARK: Export

    // The file appears under its name only once it was read back completely.
    // Nothing is written that is not encrypted. `step` can throw to cancel.
    static func create(_ folder: URL, to target: URL, password: String, confirmed: Set<Confirmation>, available: Int, rounds: Int = calibratedRounds(),
                       derive: Derive = derive, step: @escaping () throws -> Void = {}) throws -> BackupReceipt {
        guard confirmed == Set(Confirmation.allCases) else { throw UpdateExportError.notConfirmed }
        guard password.count >= minPasswordLength, bytes(of: password).count <= maxPasswordBytes else { throw UpdateExportError.weakPassword }
        guard self.rounds.contains(rounds), UpdateFile.isRealFolder(target.deletingLastPathComponent()) else { throw UpdateExportError.unreadable }
        guard !exists(target) else { throw UpdateExportError.exists }

        let (backup, receipt) = try UpdateBackup.verify(folder)
        try refuseSecrets(backup)
        let list = try UpdateFile.read(folder.appendingPathComponent(UpdateBackup.list), maxBytes: UpdateBackup.maxListBytes)
        guard updateHex(SHA256.hash(data: list)) == receipt.digest, let total = total(backup) else { throw UpdateBackupError.damaged("list") }
        let content = total + list.count + 8, size = headerBytes + content + (content / pieceBytes + 1) * tagBytes
        guard size <= available - UpdateBackup.spareBytes else { throw UpdateExportError.notEnoughSpace }

        let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let key = try derive(password, salt, rounds)
        let partial = target.appendingPathExtension("partial")
        // Left behind by an export that was stopped.
        unlink(partial.path)
        let output = Foundation.open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw UpdateExportError.unreadable }
        do {
            defer { close(output) }
            var writer = try Writer(key: key, header: header(salt: salt, rounds: rounds)) {
                try step()
                guard UpdateFile.writeAll(output, $0) else { throw UpdateExportError.notEnoughSpace }
            }
            try writer.append(number(UInt64(list.count)) + list)
            for item in backup.items where item.kind == .file {
                try add(folder.appendingPathComponent(UpdateBackup.data + "/" + item.path), item, to: &writer)
            }
            try writer.finish()
            guard UpdateFile.flush(output) else { throw UpdateExportError.unreadable }
        } catch { unlink(partial.path); throw error }
        do {
            var copy: Data?
            try read(Reader(partial, password: password, derive: { _, _, _ in key }, step: step), list: { copy = $1 }) { while try $1() != nil {} }
            guard copy == list else { throw UpdateExportError.damaged }
            try step()
            try publish(partial, target)
        } catch { unlink(partial.path); throw error }
        return receipt
    }

    private static func add(_ url: URL, _ item: UpdateBackup.Item, to writer: inout Writer) throws {
        let input = Foundation.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw UpdateBackupError.unreadable(item.path) }
        defer { close(input) }
        var hash = SHA256(), total = 0, buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            let count = Foundation.read(input, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw UpdateBackupError.unreadable(item.path) }
            if count == 0 { break }
            total += count
            guard total <= item.size else { throw UpdateBackupError.changedWhileCopying(item.path) }
            let part = Data(buffer[..<count])
            hash.update(data: part)
            try writer.append(part)
        }
        guard total == item.size, updateHex(hash.finalize()) == item.sha256 else { throw UpdateBackupError.changedWhileCopying(item.path) }
    }

    // MARK: Import

    // Makes an ordinary backup folder in the app's private storage. It has its
    // name only once everything was checked again on disk.
    static func open(_ file: URL, into folder: URL, password: String, available: Int, derive: Derive = derive, step: @escaping () throws -> Void = {}) throws -> BackupReceipt {
        guard UpdateFile.isRealFolder(folder.deletingLastPathComponent()) else { throw UpdateExportError.unreadable }
        guard !exists(folder) else { throw UpdateExportError.exists }
        let reader = try Reader(file, password: password, derive: derive, step: step)
        let partial = folder.appendingPathExtension("partial"), content = partial.appendingPathComponent(UpdateBackup.data)
        // Left behind by an import that was stopped. It is not encrypted.
        if exists(partial) { try FileManager.default.removeItem(at: partial) }
        do {
            var saved = Data(), items: [UpdateBackup.Item] = []
            try read(reader, list: { backup, bytes in
                // Every file and folder also needs some space of its own.
                let needed = reader.remaining + bytes.count + backup.items.count * 4096
                guard needed <= available - UpdateBackup.spareBytes else { throw UpdateExportError.notEnoughSpace }
                (saved, items) = (bytes, backup.items)
                try UpdateBackup.makeFolder(partial, mode: 0o700)
                try UpdateBackup.makeFolder(content, mode: 0o700)
                for item in items where item.kind == .folder { try UpdateBackup.makeFolder(content.appendingPathComponent(item.path), mode: 0o700) }
            }, file: { item, next in
                let output = Foundation.open(content.appendingPathComponent(item.path).path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard output >= 0 else { throw UpdateBackupError.unreadable(item.path) }
                defer { close(output) }
                while let part = try next() {
                    guard UpdateFile.writeAll(output, part) else { throw UpdateExportError.notEnoughSpace }
                }
                guard UpdateFile.flush(output) else { throw UpdateBackupError.unreadable(item.path) }
            })
            try UpdateBackup.flushFolders(items, in: content)
            try UpdateFile.write(saved, to: partial.appendingPathComponent(UpdateBackup.list))
            let receipt = try UpdateBackup.verify(partial).receipt
            guard receipt.digest == updateHex(SHA256.hash(data: saved)) else { throw UpdateExportError.damaged }
            try step()
            try publish(partial, folder)
            return receipt
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    // MARK: Files

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 || errno != ENOENT
    }

    // Never replaces anything.
    private static func publish(_ partial: URL, _ target: URL) throws {
        guard renamex_np(partial.path, target.path, UInt32(RENAME_EXCL)) == 0 else { throw errno == EEXIST ? UpdateExportError.exists : UpdateExportError.unreadable }
        try UpdateFile.flushFolder(target.deletingLastPathComponent())
    }
}
