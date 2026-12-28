import CryptoKit
import Foundation

// Secure device-to-device transfer protocol groundwork (offline pure CryptoKit state machine).
//
// PURPOSE: Provide an authenticated, encrypted, replay-resistant framing layer for
// future peer-to-peer transfer of non-secret payloads between two user-owned devices.
//
// SECURITY INVARIANTS:
//   - Ephemeral X25519 key agreement per session (forward secrecy; keys cleared on close).
//   - Explicit 6-digit Short Authentication String (SAS) derived over the full transcript;
//     BOTH sender and receiver must confirm matching SAS before ANY payload bytes move.
//   - Direction-separated HKDF-SHA256 keys (sender->receiver vs receiver->sender).
//   - AES-256-GCM AEAD with deterministic monotonic 96-bit chunk nonce and full AAD.
//   - Strict chunk ordering (no replay, reordering, duplication, or truncation).
//   - Hard refusal of Apple credentials, Anisette secrets, signing private keys, and pairing secrets.
//   - Zero plaintext fallback; zero network/Bonjour/Multipeer transport in this module.

enum TransferPayloadKind: String, Codable, Equatable {
    // Allowed non-secret / separately-verifiable payloads:
    case signedReleaseManifest
    case verifiedAppPackage
    case encryptedBackupBundle
    case nonSecretAppConfig

    // Explicitly forbidden secrets (hard-refused by protocol policy):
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
    case invalidHeader
    case payloadTooLarge
    case chunkTooLarge
    case invalidRole
    case wrongState
    case sessionExpired
    case sessionClosed
    case sasMismatch
    case sasNotConfirmed
    case crossSessionFrame
    case outOfOrderChunk(expected: Int, received: Int)
    case invalidChunkMetadata
    case authenticationFailed
    case incompleteTransfer
    case digestMismatch
}

struct TransferHeader: Codable, Equatable {
    static let protocolVersion = 1
    static let maxChunkBytes = 64 * 1024
    static let maxTotalBytes = 128 * 1024 * 1024

    let protocolVersion: Int
    let sessionID: UUID
    let kind: TransferPayloadKind
    let totalBytes: Int
    let totalChunks: Int
    let payloadSHA256: String
    let createdAt: Date
    let expiresAt: Date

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
        guard expiresAt > createdAt else {
            throw TransferError.invalidHeader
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
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    func validateBasic() throws {
        guard protocolVersion == Self.protocolVersion else { throw TransferError.invalidHeader }
        guard kind.isAllowedForDeviceTransfer else { throw TransferError.forbiddenPayloadKind(kind) }
        guard totalBytes > 0, totalBytes <= Self.maxTotalBytes else { throw TransferError.payloadTooLarge }
        let expectedChunks = (totalBytes + Self.maxChunkBytes - 1) / Self.maxChunkBytes
        guard totalChunks == expectedChunks else { throw TransferError.invalidHeader }
        guard expiresAt > createdAt else { throw TransferError.invalidHeader }
        guard payloadSHA256.utf8.count == 64,
              payloadSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw TransferError.invalidHeader
        }
    }
}

struct TransferFrame: Codable, Equatable {
    let sessionID: UUID
    let chunkIndex: Int
    let totalChunks: Int
    let isFinal: Bool
    let ciphertextCombined: Data
}

struct TransferHandshake: Codable, Equatable {
    let header: TransferHeader
    let ephemeralPublicKey: Data
}

final class SecureTransferSession {
    enum Role: Equatable {
        case sender
        case receiver
    }

    enum State: Equatable {
        case awaitingPeer
        case awaitingSASConfirmation(sasCode: String)
        case ready
        case transferring(nextChunk: Int)
        case completed
        case closed
    }

    let role: Role
    private(set) var state: State = .awaitingPeer
    private(set) var header: TransferHeader?
    private(set) var sasCode: String?

    private var ephemeralPrivateKey: Curve25519.KeyAgreement.PrivateKey?
    private var sendKey: SymmetricKey?
    private var receiveKey: SymmetricKey?
    private var transcriptDigest: Data?
    private var nextChunkIndex = 0
    private var receivedBuffer = Data()

    init(role: Role, header: TransferHeader? = nil) throws {
        self.role = role
        if role == .sender {
            guard let header else { throw TransferError.invalidHeader }
            try header.validateBasic()
            self.header = header
        } else {
            guard header == nil else { throw TransferError.invalidRole }
        }
        self.ephemeralPrivateKey = Curve25519.KeyAgreement.PrivateKey()
    }

    /// Produces the local handshake message to send to the peer over an untrusted channel.
    func localHandshake() throws -> TransferHandshake {
        guard state != .closed, state != .completed else { throw TransferError.sessionClosed }
        guard let privateKey = ephemeralPrivateKey else { throw TransferError.sessionClosed }
        guard let header else { throw TransferError.wrongState }
        return TransferHandshake(
            header: header,
            ephemeralPublicKey: privateKey.publicKey.rawRepresentation
        )
    }

    /// Receiver adopts the sender's handshake and derives its own ephemeral response.
    func acceptHandshake(_ peer: TransferHandshake, at now: Date) throws -> Data {
        guard role == .receiver else { throw TransferError.invalidRole }
        guard state == .awaitingPeer else { throw TransferError.wrongState }
        try peer.header.validateBasic()
        guard now < peer.header.expiresAt else {
            close()
            throw TransferError.sessionExpired
        }
        guard let privateKey = ephemeralPrivateKey else { throw TransferError.sessionClosed }
        self.header = peer.header
        try establishKeys(localPrivate: privateKey, peerPublicRaw: peer.ephemeralPublicKey, header: peer.header)
        return privateKey.publicKey.rawRepresentation
    }

    /// Sender accepts the receiver's ephemeral public key and derives the shared session keys + SAS.
    func acceptPeerPublicKey(_ peerPublicRaw: Data, at now: Date) throws {
        guard role == .sender else { throw TransferError.invalidRole }
        guard state == .awaitingPeer, let header else { throw TransferError.wrongState }
        guard now < header.expiresAt else {
            close()
            throw TransferError.sessionExpired
        }
        guard let privateKey = ephemeralPrivateKey else { throw TransferError.sessionClosed }
        try establishKeys(localPrivate: privateKey, peerPublicRaw: peerPublicRaw, header: header)
    }

    /// Explicit user confirmation of the 6-digit Short Authentication String shown on BOTH devices.
    func confirmSAS(_ userObservedCode: String, at now: Date) throws {
        guard state != .closed, state != .completed else { throw TransferError.sessionClosed }
        guard let header else { throw TransferError.wrongState }
        guard now < header.expiresAt else {
            close()
            throw TransferError.sessionExpired
        }
        guard case .awaitingSASConfirmation(let expected) = state else {
            throw TransferError.wrongState
        }
        let trimmed = userObservedCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == expected else {
            close()
            throw TransferError.sasMismatch
        }
        state = .ready
    }

    /// Sender encrypts the full payload into ordered AEAD chunks. Refuses until SAS is confirmed.
    func sealChunks(for payload: Data, at now: Date) throws -> [TransferFrame] {
        guard role == .sender else { throw TransferError.invalidRole }
        guard state != .closed, state != .completed else { throw TransferError.sessionClosed }
        guard let header, let sendKey else { throw TransferError.sasNotConfirmed }
        guard state == .ready else { throw TransferError.sasNotConfirmed }
        guard now < header.expiresAt else {
            close()
            throw TransferError.sessionExpired
        }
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
        clearKeys()
        return frames
    }

    /// Receiver authenticates and appends one chunk strictly in order.
    func openChunk(_ frame: TransferFrame, at now: Date) throws {
        guard role == .receiver else { throw TransferError.invalidRole }
        guard state != .closed, state != .completed else { throw TransferError.sessionClosed }
        guard let header, let receiveKey else { throw TransferError.sasNotConfirmed }
        guard state == .ready || state == .transferring(nextChunk: nextChunkIndex) else {
            throw TransferError.sasNotConfirmed
        }
        guard now < header.expiresAt else {
            close()
            throw TransferError.sessionExpired
        }
        guard frame.sessionID == header.sessionID else {
            throw TransferError.crossSessionFrame
        }
        guard frame.totalChunks == header.totalChunks else {
            throw TransferError.invalidChunkMetadata
        }
        guard frame.chunkIndex == nextChunkIndex else {
            throw TransferError.outOfOrderChunk(expected: nextChunkIndex, received: frame.chunkIndex)
        }
        let expectedFinal = (frame.chunkIndex == header.totalChunks - 1)
        guard frame.isFinal == expectedFinal else {
            throw TransferError.invalidChunkMetadata
        }
        // Combined = 12-byte nonce + ciphertext + 16-byte tag.
        guard frame.ciphertextCombined.count <= TransferHeader.maxChunkBytes + 28 else {
            throw TransferError.chunkTooLarge
        }

        let expectedNonce = try Self.makeNonce(chunkIndex: frame.chunkIndex)
        let aad = Self.makeAAD(header: header, chunkIndex: frame.chunkIndex, isFinal: frame.isFinal)
        let sealedBox: AES.GCM.SealedBox
        do {
            sealedBox = try AES.GCM.SealedBox(combined: frame.ciphertextCombined)
        } catch {
            throw TransferError.authenticationFailed
        }
        // Verify nonce matches deterministic monotonic sequence counter exactly.
        guard Data(sealedBox.nonce) == Data(expectedNonce) else {
            throw TransferError.authenticationFailed
        }
        let plaintext: Data
        do {
            plaintext = try AES.GCM.open(sealedBox, using: receiveKey, authenticating: aad)
        } catch {
            close()
            throw TransferError.authenticationFailed
        }
        guard plaintext.count <= TransferHeader.maxChunkBytes,
              receivedBuffer.count + plaintext.count <= header.totalBytes else {
            close()
            throw TransferError.payloadTooLarge
        }
        receivedBuffer.append(plaintext)
        nextChunkIndex += 1
        state = .transferring(nextChunk: nextChunkIndex)
    }

    /// Completes the receiver session only if every chunk arrived and SHA-256 matches the authenticated header.
    func finalize(at now: Date) throws -> Data {
        guard role == .receiver else { throw TransferError.invalidRole }
        guard state != .closed, state != .completed else { throw TransferError.sessionClosed }
        guard let header else { throw TransferError.wrongState }
        guard now < header.expiresAt else {
            close()
            throw TransferError.sessionExpired
        }
        guard nextChunkIndex == header.totalChunks, receivedBuffer.count == header.totalBytes else {
            throw TransferError.incompleteTransfer
        }
        let result = receivedBuffer
        guard updateHex(SHA256.hash(data: result)) == header.payloadSHA256 else {
            close()
            throw TransferError.digestMismatch
        }
        state = .completed
        clearKeys()
        return result
    }

    /// Immediately terminates the session and drops all ephemeral key material.
    func close() {
        state = .closed
        clearKeys()
    }

    private func clearKeys() {
        ephemeralPrivateKey = nil
        sendKey = nil
        receiveKey = nil
        transcriptDigest = nil
        sasCode = nil
        receivedBuffer = Data()
    }

    private func establishKeys(localPrivate: Curve25519.KeyAgreement.PrivateKey, peerPublicRaw: Data, header: TransferHeader) throws {
        guard let peerPublic = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicRaw) else {
            close()
            throw TransferError.authenticationFailed
        }
        let sharedSecret = try localPrivate.sharedSecretFromKeyAgreement(with: peerPublic)

        let senderPubRaw = (role == .sender) ? localPrivate.publicKey.rawRepresentation : peerPublicRaw
        let receiverPubRaw = (role == .receiver) ? localPrivate.publicKey.rawRepresentation : peerPublicRaw

        // Canonical transcript binds version, session ID, payload kind/size/digest, expiry, and BOTH directional pubkeys.
        var transcript = Data("Continuum P2P Transfer v1\n".utf8)
        transcript.append(Data(header.sessionID.uuidString.utf8))
        transcript.append(Data("\n\(header.kind.rawValue)\n\(header.totalBytes)\n\(header.totalChunks)\n\(header.payloadSHA256)\n".utf8))
        var expirySeconds = Int64(header.expiresAt.timeIntervalSince1970).bigEndian
        withUnsafeBytes(of: &expirySeconds) { transcript.append(contentsOf: $0) }
        transcript.append(senderPubRaw)
        transcript.append(receiverPubRaw)
        let digest = Data(SHA256.hash(data: transcript))
        self.transcriptDigest = digest

        // Separate HKDF keys per direction and for the 6-digit SAS code.
        let s2rKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: sharedSecret,
            salt: digest,
            info: Data("continuum-transfer-s2r".utf8),
            outputByteCount: 32
        )
        let r2sKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: sharedSecret,
            salt: digest,
            info: Data("continuum-transfer-r2s".utf8),
            outputByteCount: 32
        )
        let sasKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: sharedSecret,
            salt: digest,
            info: Data("continuum-transfer-sas".utf8),
            outputByteCount: 4
        )
        let sasBytes = sasKey.withUnsafeBytes { Array($0) }
        let sasValue = (UInt32(sasBytes[0]) << 24) | (UInt32(sasBytes[1]) << 16) | (UInt32(sasBytes[2]) << 8) | UInt32(sasBytes[3])
        let code = String(format: "%06u", sasValue % 1_000_000)

        self.sendKey = (role == .sender) ? s2rKey : r2sKey
        self.receiveKey = (role == .sender) ? r2sKey : s2rKey
        self.sasCode = code
        self.state = .awaitingSASConfirmation(sasCode: code)
        // Ephemeral private key is no longer needed after agreement.
        self.ephemeralPrivateKey = nil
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
        Data("v\(header.protocolVersion)|\(header.sessionID.uuidString)|\(header.kind.rawValue)|\(chunkIndex)|\(header.totalChunks)|\(isFinal ? 1 : 0)".utf8)
    }
}
