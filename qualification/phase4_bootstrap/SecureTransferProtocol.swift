import CryptoKit
import Foundation

// EXPERIMENTAL OFFLINE PROTOCOL GROUNDWORK — NOT CRYPTOGRAPHICALLY REVIEWED
// AND NOT AUTHORIZED FOR PRODUCTION SYNC OR LIVE TRANSPORT.
//
// Before any real Wi-Fi/LAN/Multipeer transport is built, this prototype MUST
// undergo independent cryptographic review (or be replaced by a reviewed standard
// PAKE such as SPAKE2+/CPace or an audited commitment-based SAS protocol).
//
// Design properties exercised offline here:
//   - 2-round commitment-based ephemeral X25519 handshake:
//       1) Sender sends TransferOffer(header, SHA256 commitment to senderPubKey + senderNonce).
//       2) Receiver replies with TransferResponse(sessionID, receiverPubKey, receiverNonce).
//       3) Sender reveals TransferReveal(sessionID, senderPubKey, senderNonce).
//       Receiver verifies commitment BEFORE deriving shared secret (prevents adaptive
//       key substitution / search after seeing the peer's public key).
//   - Bounded, canonicalized integer epoch timestamps (both createdAt AND expiresAt)
//     with max 5-minute lifetime; never traps on distantPast/distantFuture/NaN/inf.
//   - True bilateral transcript-bound HMAC confirmation:
//       BOTH sender AND receiver must confirm local 6-digit SAS AND verify the peer's
//       signed `TransferPeerConfirmation` before ANY chunk may be sealed or opened.
//   - Rate-limiting / lockout after repeated failed handshakes or SAS mismatches.
//   - Serialized session transitions via NSLock.
//   - Payload schema + secret-content exclusion checks on BOTH sender and receiver.
//   - Conservative 16 MiB experimental framing cap (no sync authorization).

enum TransferPayloadKind: String, Codable, Equatable {
    case signedReleaseManifest
    case verifiedAppPackage
    case encryptedBackupBundle
    case nonSecretAppConfig

    case appleCredentials
    case anisetteData
    case signingPrivateKey
    case pairingSecret

    var isAllowedForDeviceTransfer: Bool {
        switch self {
        case .signedReleaseManifest, .verifiedAppPackage, .encryptedBackupBundle, .nonSecretAppConfig:
            return true
        case .appleCredentials, .anisetteData, .signingPrivateKey, .pairingSecret:
            return false
        }
    }
}

enum TransferError: Error, Equatable {
    case forbiddenPayloadKind(TransferPayloadKind)
    case forbiddenPayloadContent
    case invalidPayloadSchema
    case invalidHeader
    case invalidTimestamp
    case payloadTooLarge
    case chunkTooLarge
    case invalidRole
    case wrongState
    case sessionExpired
    case sessionClosed
    case rateLimited
    case commitmentMismatch
    case sasMismatch
    case peerNotConfirmed
    case crossSessionFrame
    case outOfOrderChunk(expected: Int, received: Int)
    case invalidChunkMetadata
    case authenticationFailed
    case incompleteTransfer
    case digestMismatch
}

struct TransferHeader: Codable, Equatable {
    static let protocolVersion = 2
    static let maxChunkBytes = 64 * 1024
    /// Conservative experimental in-memory framing cap (no production sync authorization).
    static let maxTotalBytes = 16 * 1024 * 1024
    static let maxLifetimeSeconds: Int64 = 300
    static let minEpochSeconds: Double = 1_577_836_800 // 2020-01-01T00:00:00Z
    static let maxEpochSeconds: Double = 4_102_444_800 // 2100-01-01T00:00:00Z

    let protocolVersion: Int
    let sessionID: UUID
    let kind: TransferPayloadKind
    let totalBytes: Int
    let totalChunks: Int
    let payloadSHA256: String
    let createdAtEpochSeconds: Int64
    let expiresAtEpochSeconds: Int64

    init(
        sessionID: UUID = UUID(),
        kind: TransferPayloadKind,
        totalBytes: Int,
        payloadSHA256: String,
        createdAt: Date,
        expiresAt: Date
    ) throws {
        guard kind.isAllowedForDeviceTransfer else {
            throw TransferError.forbiddenPayloadKind(kind)
        }
        guard totalBytes > 0, totalBytes <= Self.maxTotalBytes else {
            throw TransferError.payloadTooLarge
        }
        let createdSec = try Self.safeEpochSeconds(createdAt)
        let expiresSec = try Self.safeEpochSeconds(expiresAt)
        guard expiresSec > createdSec, expiresSec - createdSec <= Self.maxLifetimeSeconds else {
            throw TransferError.invalidTimestamp
        }
        guard payloadSHA256.utf8.count == 64,
              payloadSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw TransferError.invalidHeader
        }
        let chunks = (totalBytes + Self.maxChunkBytes - 1) / Self.maxChunkBytes
        self.protocolVersion = Self.protocolVersion
        self.sessionID = sessionID
        self.kind = kind
        self.totalBytes = totalBytes
        self.totalChunks = chunks
        self.payloadSHA256 = payloadSHA256
        self.createdAtEpochSeconds = createdSec
        self.expiresAtEpochSeconds = expiresSec
    }

    static func safeEpochSeconds(_ date: Date) throws -> Int64 {
        let raw = date.timeIntervalSince1970
        guard raw.isFinite, raw >= minEpochSeconds, raw <= maxEpochSeconds else {
            throw TransferError.invalidTimestamp
        }
        return Int64(raw.rounded(.down))
    }

    func validateBasic() throws {
        guard protocolVersion == Self.protocolVersion else { throw TransferError.invalidHeader }
        guard kind.isAllowedForDeviceTransfer else { throw TransferError.forbiddenPayloadKind(kind) }
        guard totalBytes > 0, totalBytes <= Self.maxTotalBytes else { throw TransferError.payloadTooLarge }
        let expectedChunks = (totalBytes + Self.maxChunkBytes - 1) / Self.maxChunkBytes
        guard totalChunks == expectedChunks else { throw TransferError.invalidHeader }
        guard Double(createdAtEpochSeconds) >= Self.minEpochSeconds,
              Double(expiresAtEpochSeconds) <= Self.maxEpochSeconds,
              expiresAtEpochSeconds > createdAtEpochSeconds,
              expiresAtEpochSeconds - createdAtEpochSeconds <= Self.maxLifetimeSeconds else {
            throw TransferError.invalidTimestamp
        }
        guard payloadSHA256.utf8.count == 64,
              payloadSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw TransferError.invalidHeader
        }
    }
}

struct TransferOffer: Codable, Equatable {
    let header: TransferHeader
    /// SHA-256 commitment over sender ephemeral public key + sender 32-byte nonce.
    let senderKeyCommitment: Data
}

struct TransferResponse: Codable, Equatable {
    let sessionID: UUID
    let receiverPublicKey: Data
    let receiverNonce: Data
}

struct TransferReveal: Codable, Equatable {
    let sessionID: UUID
    let senderPublicKey: Data
    let senderNonce: Data
}

struct TransferPeerConfirmation: Codable, Equatable {
    enum Direction: String, Codable, Equatable {
        case senderToReceiver
        case receiverToSender
    }
    let sessionID: UUID
    let direction: Direction
    let mac: Data
}

struct TransferFrame: Codable, Equatable {
    let sessionID: UUID
    let chunkIndex: Int
    let totalChunks: Int
    let isFinal: Bool
    let ciphertextCombined: Data
}

/// Failure rate limiter / lockout for repeated failed handshakes or SAS mismatches.
final class TransferRateLimiter {
    private let lock = NSLock()
    private let maxFailures: Int
    private let cooldownSeconds: TimeInterval
    private var failures = 0
    private var lockedUntil: Date?

    init(maxFailures: Int = 3, cooldownSeconds: TimeInterval = 60) {
        self.maxFailures = maxFailures
        self.cooldownSeconds = cooldownSeconds
    }

    func checkAllowed(at now: Date) throws {
        lock.lock()
        defer { lock.unlock() }
        if let until = lockedUntil {
            if now < until { throw TransferError.rateLimited }
            lockedUntil = nil
            failures = 0
        }
    }

    func recordFailure(at now: Date) {
        lock.lock()
        defer { lock.unlock() }
        failures += 1
        if failures >= maxFailures {
            lockedUntil = now.addingTimeInterval(cooldownSeconds)
        }
    }

    func recordSuccess() {
        lock.lock()
        defer { lock.unlock() }
        failures = 0
        lockedUntil = nil
    }
}

/// Validates declared payload kind structure and screens out secret-bearing payloads.
enum TransferPayloadValidator {
    private static let forbiddenMarkers: [String] = [
        "rootprivatekey",
        "hostprivatekey",
        "escrowbag",
        "private_key",
        "-----begin private key-----",
        "-----begin rsa private key-----",
        "-----begin ec private key-----",
        "x-apple-i-md",
        "adi.pb",
        "authorization: bearer",
        "\"password\"",
        "\"appspecificpassword\"",
    ]

    static func validate(payload: Data, kind: TransferPayloadKind) throws {
        guard kind.isAllowedForDeviceTransfer else {
            throw TransferError.forbiddenPayloadKind(kind)
        }
        guard !payload.isEmpty, payload.count <= TransferHeader.maxTotalBytes else {
            throw TransferError.payloadTooLarge
        }

        // Screen UTF-8 text view (lossy lowercased) for secret-bearing markers regardless of declared kind.
        let lowered = String(decoding: payload, as: UTF8.self).lowercased()
        for marker in forbiddenMarkers where lowered.contains(marker) {
            throw TransferError.forbiddenPayloadContent
        }

        switch kind {
        case .signedReleaseManifest:
            guard payload.count <= UpdateTrust.maxBytes,
                  (try? JSONDecoder().decode(SignedFile.self, from: payload)) != nil else {
                throw TransferError.invalidPayloadSchema
            }
        case .verifiedAppPackage:
            guard payload.count >= 4,
                  payload[payload.startIndex] == 0x50,
                  payload[payload.startIndex + 1] == 0x4B,
                  payload[payload.startIndex + 2] == 0x03,
                  payload[payload.startIndex + 3] == 0x04 else {
                throw TransferError.invalidPayloadSchema
            }
        case .encryptedBackupBundle:
            // Envelope check only; full UpdateBackup verification runs on receipt.
            guard payload.count >= 16 else {
                throw TransferError.invalidPayloadSchema
            }
        case .nonSecretAppConfig:
            guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
                throw TransferError.invalidPayloadSchema
            }
            let lowerKeys = Set(obj.keys.map { $0.lowercased() })
            let bannedKeys: Set<String> = ["password", "token", "secret", "privatekey", "pairing", "anisette", "cookie", "session"]
            if !lowerKeys.isDisjoint(with: bannedKeys) {
                throw TransferError.forbiddenPayloadContent
            }
        case .appleCredentials, .anisetteData, .signingPrivateKey, .pairingSecret:
            throw TransferError.forbiddenPayloadKind(kind)
        }
    }
}

final class SecureTransferSession {
    enum Role: Equatable {
        case sender
        case receiver
    }

    enum State: Equatable {
        case awaitingOfferOrResponse
        case awaitingReveal
        case awaitingSASConfirmation(sasCode: String)
        case awaitingPeerConfirmation
        case ready
        case transferring(nextChunk: Int)
        case completed
        case closed
    }

    static let nonceLength = 32

    let role: Role
    private let lock = NSLock()
    private let rateLimiter: TransferRateLimiter?

    private(set) var state: State = .awaitingOfferOrResponse
    private(set) var header: TransferHeader?
    private(set) var sasCode: String?

    private var ephemeralPrivateKey: Curve25519.KeyAgreement.PrivateKey?
    private var localNonce: Data
    private var senderKeyCommitment: Data?
    private var peerPublicKey: Data?
    private var peerNonce: Data?

    private var sendKey: SymmetricKey?
    private var receiveKey: SymmetricKey?
    private var localConfirmKey: SymmetricKey?
    private var peerConfirmKey: SymmetricKey?
    private var transcriptDigest: Data?
    private var localSASConfirmed = false
    private var peerSASConfirmed = false
    private var nextChunkIndex = 0
    private var receivedBuffer = Data()

    init(role: Role, header: TransferHeader? = nil, rateLimiter: TransferRateLimiter? = nil) throws {
        self.role = role
        self.rateLimiter = rateLimiter
        if role == .sender {
            guard let header else { throw TransferError.invalidHeader }
            try header.validateBasic()
            self.header = header
        } else {
            guard header == nil else { throw TransferError.invalidRole }
        }
        self.ephemeralPrivateKey = Curve25519.KeyAgreement.PrivateKey()
        self.localNonce = Self.randomBytes(count: Self.nonceLength)
    }

    // MARK: - 2-Round Commitment-Based Handshake

    /// Round 1 (Sender): publish header + commitment to (senderPubKey, senderNonce).
    func makeOffer(at now: Date) throws -> TransferOffer {
        lock.lock()
        defer { lock.unlock() }
        try rateLimiter?.checkAllowed(at: now)
        guard role == .sender else { throw TransferError.invalidRole }
        guard state == .awaitingOfferOrResponse else { throw TransferError.wrongState }
        guard let header, let priv = ephemeralPrivateKey else { throw TransferError.sessionClosed }
        try checkNotExpired(header: header, at: now)

        let commitment = Self.computeCommitment(
            sessionID: header.sessionID,
            senderNonce: localNonce,
            senderPublicKey: priv.publicKey.rawRepresentation
        )
        self.senderKeyCommitment = commitment
        return TransferOffer(header: header, senderKeyCommitment: commitment)
    }

    /// Round 2 (Receiver): store sender commitment, then send receiver ephemeral pubkey + nonce.
    func acceptOffer(_ offer: TransferOffer, at now: Date) throws -> TransferResponse {
        lock.lock()
        defer { lock.unlock() }
        try rateLimiter?.checkAllowed(at: now)
        guard role == .receiver else { throw TransferError.invalidRole }
        guard state == .awaitingOfferOrResponse else { throw TransferError.wrongState }
        try offer.header.validateBasic()
        try checkNotExpired(header: offer.header, at: now)
        guard offer.senderKeyCommitment.count == 32 else {
            failClosedLocked(at: now)
            throw TransferError.commitmentMismatch
        }
        guard let priv = ephemeralPrivateKey else { throw TransferError.sessionClosed }

        self.header = offer.header
        self.senderKeyCommitment = offer.senderKeyCommitment
        self.state = .awaitingReveal
        return TransferResponse(
            sessionID: offer.header.sessionID,
            receiverPublicKey: priv.publicKey.rawRepresentation,
            receiverNonce: localNonce
        )
    }

    /// Round 3 (Sender): accept receiver response, derive keys, and return reveal message.
    func acceptResponseAndReveal(_ response: TransferResponse, at now: Date) throws -> TransferReveal {
        lock.lock()
        defer { lock.unlock() }
        try rateLimiter?.checkAllowed(at: now)
        guard role == .sender else { throw TransferError.invalidRole }
        guard state == .awaitingOfferOrResponse,
              let header,
              let commitment = senderKeyCommitment,
              let priv = ephemeralPrivateKey else {
            throw TransferError.wrongState
        }
        try checkNotExpired(header: header, at: now)
        guard response.sessionID == header.sessionID else {
            failClosedLocked(at: now)
            throw TransferError.crossSessionFrame
        }
        guard response.receiverNonce.count == Self.nonceLength else {
            failClosedLocked(at: now)
            throw TransferError.authenticationFailed
        }

        let senderPub = priv.publicKey.rawRepresentation
        let senderNonceCopy = localNonce
        try establishKeysLocked(
            localPrivate: priv,
            senderPubRaw: senderPub,
            senderNonce: senderNonceCopy,
            receiverPubRaw: response.receiverPublicKey,
            receiverNonce: response.receiverNonce,
            commitment: commitment,
            header: header,
            at: now
        )
        return TransferReveal(
            sessionID: header.sessionID,
            senderPublicKey: senderPub,
            senderNonce: senderNonceCopy
        )
    }

    /// Receiver verifies sender reveal against the Round-1 commitment BEFORE deriving keys.
    func acceptReveal(_ reveal: TransferReveal, at now: Date) throws {
        lock.lock()
        defer { lock.unlock() }
        try rateLimiter?.checkAllowed(at: now)
        guard role == .receiver else { throw TransferError.invalidRole }
        guard state == .awaitingReveal,
              let header,
              let commitment = senderKeyCommitment,
              let priv = ephemeralPrivateKey else {
            throw TransferError.wrongState
        }
        try checkNotExpired(header: header, at: now)
        guard reveal.sessionID == header.sessionID else {
            failClosedLocked(at: now)
            throw TransferError.crossSessionFrame
        }
        guard reveal.senderNonce.count == Self.nonceLength else {
            failClosedLocked(at: now)
            throw TransferError.commitmentMismatch
        }
        let recomputed = Self.computeCommitment(
            sessionID: header.sessionID,
            senderNonce: reveal.senderNonce,
            senderPublicKey: reveal.senderPublicKey
        )
        guard recomputed == commitment else {
            failClosedLocked(at: now)
            throw TransferError.commitmentMismatch
        }

        try establishKeysLocked(
            localPrivate: priv,
            senderPubRaw: reveal.senderPublicKey,
            senderNonce: reveal.senderNonce,
            receiverPubRaw: priv.publicKey.rawRepresentation,
            receiverNonce: localNonce,
            commitment: commitment,
            header: header,
            at: now
        )
    }

    // MARK: - Bilateral Transcript-Bound SAS Confirmation

    /// Confirms the locally displayed 6-digit SAS and returns an authenticated confirmation
    /// message for the peer. Does NOT unlock sending/receiving until peer confirmation arrives.
    func confirmLocalSAS(_ userObservedCode: String, at now: Date) throws -> TransferPeerConfirmation {
        lock.lock()
        defer { lock.unlock() }
        guard state != .closed, state != .completed else { throw TransferError.sessionClosed }
        guard let header, let transcript = transcriptDigest, let confirmKey = localConfirmKey else {
            throw TransferError.wrongState
        }
        try checkNotExpired(header: header, at: now)
        guard case .awaitingSASConfirmation(let expected) = state else {
            throw TransferError.wrongState
        }
        let trimmed = userObservedCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == expected else {
            failClosedLocked(at: now)
            throw TransferError.sasMismatch
        }

        localSASConfirmed = true
        let direction: TransferPeerConfirmation.Direction = (role == .sender) ? .senderToReceiver : .receiverToSender
        let mac = Self.computeConfirmMAC(key: confirmKey, direction: direction, transcript: transcript, sasCode: expected)
        state = peerSASConfirmed ? .ready : .awaitingPeerConfirmation
        if state == .ready { rateLimiter?.recordSuccess() }
        return TransferPeerConfirmation(sessionID: header.sessionID, direction: direction, mac: mac)
    }

    /// Verifies the peer's transcript-bound confirmation HMAC. Unlocks `.ready` ONLY when
    /// BOTH local user confirmation AND verified peer confirmation have completed.
    func acceptPeerConfirmation(_ confirmation: TransferPeerConfirmation, at now: Date) throws {
        lock.lock()
        defer { lock.unlock() }
        guard state != .closed, state != .completed else { throw TransferError.sessionClosed }
        guard let header, let transcript = transcriptDigest, let confirmKey = peerConfirmKey, let sas = sasCode else {
            throw TransferError.wrongState
        }
        try checkNotExpired(header: header, at: now)
        guard confirmation.sessionID == header.sessionID else {
            failClosedLocked(at: now)
            throw TransferError.crossSessionFrame
        }
        let expectedDirection: TransferPeerConfirmation.Direction = (role == .sender) ? .receiverToSender : .senderToReceiver
        guard confirmation.direction == expectedDirection else {
            failClosedLocked(at: now)
            throw TransferError.authenticationFailed
        }
        let expectedMAC = Self.computeConfirmMAC(key: confirmKey, direction: expectedDirection, transcript: transcript, sasCode: sas)
        guard confirmation.mac == expectedMAC else {
            failClosedLocked(at: now)
            throw TransferError.authenticationFailed
        }

        peerSASConfirmed = true
        if localSASConfirmed {
            state = .ready
            rateLimiter?.recordSuccess()
        }
    }

    // MARK: - Authenticated Chunk Transfer

    func sealChunks(for payload: Data, at now: Date) throws -> [TransferFrame] {
        lock.lock()
        defer { lock.unlock() }
        guard role == .sender else { throw TransferError.invalidRole }
        guard state != .closed, state != .completed else { throw TransferError.sessionClosed }
        guard localSASConfirmed, peerSASConfirmed, state == .ready,
              let header, let sendKey else {
            throw TransferError.peerNotConfirmed
        }
        try checkNotExpired(header: header, at: now)
        try TransferPayloadValidator.validate(payload: payload, kind: header.kind)
        guard payload.count == header.totalBytes else { throw TransferError.payloadTooLarge }
        guard updateHex(SHA256.hash(data: payload)) == header.payloadSHA256 else {
            throw TransferError.digestMismatch
        }

        var frames: [TransferFrame] = []
        frames.reserveCapacity(header.totalChunks)
        var offset = 0
        for index in 0..<header.totalChunks {
            let end = min(offset + TransferHeader.maxChunkBytes, payload.count)
            let chunk = payload.subdata(in: offset..<end)
            let isFinal = (index == header.totalChunks - 1)
            let nonce = try Self.makeNonce(chunkIndex: index)
            let aad = Self.makeAAD(header: header, chunkIndex: index, isFinal: isFinal)
            let sealed = try AES.GCM.seal(chunk, using: sendKey, nonce: nonce, authenticating: aad)
            guard let combined = sealed.combined else { throw TransferError.authenticationFailed }
            frames.append(TransferFrame(
                sessionID: header.sessionID,
                chunkIndex: index,
                totalChunks: header.totalChunks,
                isFinal: isFinal,
                ciphertextCombined: combined
            ))
            offset = end
        }
        state = .completed
        clearKeysLocked()
        return frames
    }

    func openChunk(_ frame: TransferFrame, at now: Date) throws {
        lock.lock()
        defer { lock.unlock() }
        guard role == .receiver else { throw TransferError.invalidRole }
        guard state != .closed, state != .completed else { throw TransferError.sessionClosed }
        guard localSASConfirmed, peerSASConfirmed,
              (state == .ready || state == .transferring(nextChunk: nextChunkIndex)),
              let header, let receiveKey else {
            throw TransferError.peerNotConfirmed
        }
        try checkNotExpired(header: header, at: now)
        guard frame.sessionID == header.sessionID else { throw TransferError.crossSessionFrame }
        guard frame.totalChunks == header.totalChunks else { throw TransferError.invalidChunkMetadata }
        guard frame.chunkIndex == nextChunkIndex else {
            throw TransferError.outOfOrderChunk(expected: nextChunkIndex, received: frame.chunkIndex)
        }
        let expectedFinal = (frame.chunkIndex == header.totalChunks - 1)
        guard frame.isFinal == expectedFinal else { throw TransferError.invalidChunkMetadata }
        guard frame.ciphertextCombined.count <= TransferHeader.maxChunkBytes + 28 else {
            throw TransferError.chunkTooLarge
        }

        let expectedNonce = try Self.makeNonce(chunkIndex: frame.chunkIndex)
        let aad = Self.makeAAD(header: header, chunkIndex: frame.chunkIndex, isFinal: frame.isFinal)
        let sealedBox: AES.GCM.SealedBox
        do {
            sealedBox = try AES.GCM.SealedBox(combined: frame.ciphertextCombined)
        } catch {
            failClosedLocked(at: now)
            throw TransferError.authenticationFailed
        }
        guard Data(sealedBox.nonce) == Data(expectedNonce) else {
            failClosedLocked(at: now)
            throw TransferError.authenticationFailed
        }
        let plaintext: Data
        do {
            plaintext = try AES.GCM.open(sealedBox, using: receiveKey, authenticating: aad)
        } catch {
            failClosedLocked(at: now)
            throw TransferError.authenticationFailed
        }
        guard plaintext.count <= TransferHeader.maxChunkBytes,
              receivedBuffer.count + plaintext.count <= header.totalBytes else {
            failClosedLocked(at: now)
            throw TransferError.payloadTooLarge
        }
        receivedBuffer.append(plaintext)
        nextChunkIndex += 1
        state = .transferring(nextChunk: nextChunkIndex)
    }

    func finalize(at now: Date) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard role == .receiver else { throw TransferError.invalidRole }
        guard state != .closed, state != .completed else { throw TransferError.sessionClosed }
        guard let header else { throw TransferError.wrongState }
        try checkNotExpired(header: header, at: now)
        guard nextChunkIndex == header.totalChunks, receivedBuffer.count == header.totalBytes else {
            throw TransferError.incompleteTransfer
        }
        let result = receivedBuffer
        guard updateHex(SHA256.hash(data: result)) == header.payloadSHA256 else {
            failClosedLocked(at: now)
            throw TransferError.digestMismatch
        }
        do {
            try TransferPayloadValidator.validate(payload: result, kind: header.kind)
        } catch {
            failClosedLocked(at: now)
            throw error
        }
        state = .completed
        clearKeysLocked()
        return result
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        state = .closed
        clearKeysLocked()
    }

    // MARK: - Internal Helpers

    private func checkNotExpired(header: TransferHeader, at now: Date) throws {
        let nowSec = try TransferHeader.safeEpochSeconds(now)
        if nowSec >= header.expiresAtEpochSeconds {
            state = .closed
            clearKeysLocked()
            throw TransferError.sessionExpired
        }
    }

    private func failClosedLocked(at now: Date) {
        rateLimiter?.recordFailure(at: now)
        state = .closed
        clearKeysLocked()
    }

    private func clearKeysLocked() {
        ephemeralPrivateKey = nil
        localNonce = Data()
        senderKeyCommitment = nil
        peerPublicKey = nil
        peerNonce = nil
        sendKey = nil
        receiveKey = nil
        localConfirmKey = nil
        peerConfirmKey = nil
        transcriptDigest = nil
        sasCode = nil
        localSASConfirmed = false
        peerSASConfirmed = false
        receivedBuffer = Data()
    }

    private func establishKeysLocked(
        localPrivate: Curve25519.KeyAgreement.PrivateKey,
        senderPubRaw: Data,
        senderNonce: Data,
        receiverPubRaw: Data,
        receiverNonce: Data,
        commitment: Data,
        header: TransferHeader,
        at now: Date
    ) throws {
        let peerRaw = (role == .sender) ? receiverPubRaw : senderPubRaw
        guard let peerPublic = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerRaw) else {
            failClosedLocked(at: now)
            throw TransferError.authenticationFailed
        }
        let sharedSecret = try localPrivate.sharedSecretFromKeyAgreement(with: peerPublic)

        var transcript = Data("Continuum P2P Transfer v2\n".utf8)
        transcript.append(Data(header.sessionID.uuidString.utf8))
        transcript.append(Data("\n\(header.kind.rawValue)\n\(header.totalBytes)\n\(header.totalChunks)\n\(header.payloadSHA256)\n\(header.createdAtEpochSeconds)\n\(header.expiresAtEpochSeconds)\n".utf8))
        transcript.append(commitment)
        transcript.append(senderNonce)
        transcript.append(receiverNonce)
        transcript.append(senderPubRaw)
        transcript.append(receiverPubRaw)
        let digest = Data(SHA256.hash(data: transcript))
        self.transcriptDigest = digest

        let s2rKey = sharedSecret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: digest, sharedInfo: Data("continuum-v2-s2r".utf8), outputByteCount: 32)
        let r2sKey = sharedSecret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: digest, sharedInfo: Data("continuum-v2-r2s".utf8), outputByteCount: 32)
        let cS2R = sharedSecret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: digest, sharedInfo: Data("continuum-v2-confirm-s2r".utf8), outputByteCount: 32)
        let cR2S = sharedSecret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: digest, sharedInfo: Data("continuum-v2-confirm-r2s".utf8), outputByteCount: 32)
        let sasKey = sharedSecret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: digest, sharedInfo: Data("continuum-v2-sas".utf8), outputByteCount: 4)

        let sasBytes = sasKey.withUnsafeBytes { Array($0) }
        let sasValue = (UInt32(sasBytes[0]) << 24) | (UInt32(sasBytes[1]) << 16) | (UInt32(sasBytes[2]) << 8) | UInt32(sasBytes[3])
        let code = String(format: "%06u", sasValue % 1_000_000)

        self.sendKey = (role == .sender) ? s2rKey : r2sKey
        self.receiveKey = (role == .sender) ? r2sKey : s2rKey
        self.localConfirmKey = (role == .sender) ? cS2R : cR2S
        self.peerConfirmKey = (role == .sender) ? cR2S : cS2R
        self.sasCode = code
        self.state = .awaitingSASConfirmation(sasCode: code)
        self.ephemeralPrivateKey = nil
    }

    private static func computeCommitment(sessionID: UUID, senderNonce: Data, senderPublicKey: Data) -> Data {
        var h = SHA256()
        h.update(data: Data("Continuum Commitment v2\n".utf8))
        h.update(data: Data(sessionID.uuidString.utf8))
        h.update(data: senderNonce)
        h.update(data: senderPublicKey)
        return Data(h.finalize())
    }

    private static func computeConfirmMAC(
        key: SymmetricKey,
        direction: TransferPeerConfirmation.Direction,
        transcript: Data,
        sasCode: String
    ) -> Data {
        var msg = Data("Continuum Confirm v2\n\(direction.rawValue)\n\(sasCode)\n".utf8)
        msg.append(transcript)
        return Data(HMAC<SHA256>.authenticationCode(for: msg, using: key))
    }

    private static func makeNonce(chunkIndex: Int) throws -> AES.GCM.Nonce {
        guard chunkIndex >= 0 else { throw TransferError.invalidChunkMetadata }
        var bytes = [UInt8](repeating: 0, count: 12)
        var indexBE = UInt64(chunkIndex).bigEndian
        withUnsafeBytes(of: &indexBE) { raw in
            for i in 0..<8 {
                bytes[4 + i] = raw[i]
            }
        }
        return try AES.GCM.Nonce(data: Data(bytes))
    }

    private static func makeAAD(header: TransferHeader, chunkIndex: Int, isFinal: Bool) -> Data {
        Data("v\(header.protocolVersion)|\(header.sessionID.uuidString)|\(header.kind.rawValue)|\(header.createdAtEpochSeconds)|\(header.expiresAtEpochSeconds)|\(chunkIndex)|\(header.totalChunks)|\(isFinal ? 1 : 0)".utf8)
    }

    private static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            bytes[i] = UInt8.random(in: 0...255)
        }
        return Data(bytes)
    }
}
