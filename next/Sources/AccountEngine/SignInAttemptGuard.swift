// Continuum Next — AccountEngine: Durable sign-in attempt guard.
// Ported from `AuthLimit` in `qualification/phase4_installer/continuum_setup/signin.py`.
//
// RULES (from 2026-12-30 account-lock incident):
// - Zero credentials or account identifiers stored on disk.
// - Durable `.pending` state is written BEFORE any password proof can be sent.
// - One attempt per owner consent; no automatic retries.
// - Corrupt/unreadable guard state or uncertain/locked failures stay `.blocked`
//   until the owner explicitly reviews and clears the block.

import ContinuumCore
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public actor SignInAttemptGuard {
    public enum State: String, Codable, Equatable, Sendable {
        case ready
        case retry
        case pending
        case blocked
    }

    public enum Outcome: Equatable, Sendable {
        case succeeded
        case cancelledBeforeSend
        case preAccountUnavailable
        case confirmedWrongPasswordFirstProof
        case uncertainOrOtherFailure
    }

    private struct GuardFile: Codable {
        var schema = ContractVersion.current
        var state: State = .ready
    }

    public static let maxBytes = 64 * 1024
    private let fileURL: URL
    private var usedConsentTimestamps: Set<Date> = []

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    private func load() throws -> GuardFile {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return GuardFile() }
        let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw AccountError.signInBlockedUntilReviewed }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1,
              info.st_size >= 0,
              info.st_size <= off_t(Self.maxBytes) else {
            throw AccountError.signInBlockedUntilReviewed
        }

        let expected = Int(info.st_size)
        var data = Data()
        data.reserveCapacity(expected)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < expected {
            let toRead = min(buffer.count, expected - data.count)
            let count = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, toRead, off_t(data.count)) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw AccountError.signInBlockedUntilReviewed }
            data.append(contentsOf: buffer[..<count])
        }

        guard let decoded = try? JSONDecoder().decode(GuardFile.self, from: data),
              decoded.schema == ContractVersion.current else {
            throw AccountError.signInBlockedUntilReviewed
        }
        return decoded
    }

    private func save(_ file: GuardFile) throws {
        let data = try JSONEncoder().encode(file)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: fileURL, options: .atomic)
        #endif
    }

    public func currentState() throws -> State {
        try load().state
    }

    /// Consumes `consent` (one attempt per consent) and durably writes `.pending`
    /// before any sign-in request can be dispatched. Returns the prior state.
    @discardableResult
    public func begin(consent: AccountMutationConsent) throws -> State {
        guard consent.ownerConfirmed, consent.action == .signIn else {
            throw AccountError.consentRequired(.signIn)
        }
        guard usedConsentTimestamps.insert(consent.confirmedAt).inserted else {
            throw AccountError.consentRequired(.signIn)
        }
        let current = try load()
        guard current.state == .ready || current.state == .retry else {
            throw AccountError.signInBlockedUntilReviewed
        }
        try save(GuardFile(schema: ContractVersion.current, state: .pending))
        return current.state
    }

    @discardableResult
    public func finish(previousState: State, outcome: Outcome) throws -> State {
        let nextState: State
        switch outcome {
        case .succeeded:
            nextState = .ready
        case .cancelledBeforeSend, .preAccountUnavailable:
            nextState = previousState
        case .confirmedWrongPasswordFirstProof:
            nextState = (previousState == .ready) ? .retry : .blocked
        case .uncertainOrOtherFailure:
            nextState = .blocked
        }
        try save(GuardFile(schema: ContractVersion.current, state: nextState))
        return nextState
    }

    /// Owner-only reset after reviewing why sign-in was blocked.
    public func clearBlockAfterOwnerReview(consent: AccountMutationConsent) throws {
        guard consent.ownerConfirmed, consent.action == .signIn else {
            throw AccountError.consentRequired(.signIn)
        }
        try save(GuardFile(schema: ContractVersion.current, state: .ready))
    }
}
