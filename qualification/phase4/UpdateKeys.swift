import CryptoKit
import Foundation

// Who may publish an update. An offline root key, held by the owner, signs a
// short list of release keys. Only the public half of the root is in the app,
// and nothing that arrives with a package or a feed can add to it. This has
// nothing to do with the Apple certificate that signs the app on a device.

// A signed file: the exact bytes that were signed, and by which key.
struct SignedFile: Codable {
    let keyID: String
    let payload: Data
    let signature: Data

    // `context` keeps a signature made for one purpose from being used for another.
    static func open(_ data: Data, maxBytes: Int, context: Data, key: (String) throws -> Data?) throws -> Data {
        guard data.count <= maxBytes else { throw UpdateReleaseError.tooLarge }
        guard let file = try? JSONDecoder().decode(SignedFile.self, from: data) else { throw UpdateReleaseError.malformed }
        guard let raw = try key(file.keyID), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
            throw UpdateReleaseError.unknownKey
        }
        guard key.isValidSignature(file.signature, for: context + file.payload) else { throw UpdateReleaseError.badSignature }
        // Nothing in the payload is looked at before this point.
        struct Version: Codable { let schema: Int }
        guard let version = try? JSONDecoder().decode(Version.self, from: file.payload) else { throw UpdateReleaseError.malformed }
        guard version.schema == 1 else { throw UpdateReleaseError.unsupportedSchema }
        return file.payload
    }
}

// The newest key list this installation has seen, and the keys it allows.
struct AcceptedKeys: Codable, Equatable {
    let epoch: Int
    let digest: String
    let publishers: Set<String>
    let releaseFloor: Int
    // The signed list itself, so that it can be checked again at any time.
    let file: Data
}

struct PublisherKeys: Equatable {
    struct Key: Codable, Equatable {
        let id: String
        let publicKey: Data
        let channels: Set<String>
        // Two keys overlap only for as long as the list says.
        let validFrom: Date
        let validUntil: Date

        var fingerprint: String { updateHex(SHA256.hash(data: publicKey)) }
    }

    let accepted: AcceptedKeys
    let expiresAt: Date
    fileprivate let keys: [Key]
    var epoch: Int { accepted.epoch }

    func key(_ id: String, channel: String, now: Date) throws -> Key? {
        // An old list may be missing a revocation, so it stops working.
        guard expiresAt > now else { throw UpdateReleaseError.keysExpired }
        guard let key = keys.first(where: { $0.id == id }) else { return nil }
        guard key.channels.contains(channel), key.validFrom <= now, now < key.validUntil else { throw UpdateReleaseError.keyNotValid }
        return key
    }
}

struct UpdateRoot {
    static let maxBytes = 32 * 1024
    static let maxKeys = 8
    static let context = Data("Continuum publisher keys v1\n".utf8)

    // Built into the app. Losing every one of these cannot be repaired from
    // here: it takes a new build that the user gets and trusts another way.
    let keys: [String: Data]

    private struct List: Codable {
        let schema: Int
        // Only ever goes up. A key that is not in the newest list is revoked.
        let epoch: Int
        let expiresAt: Date
        // No release below this number, whoever signed it.
        let releaseFloor: Int
        let keys: [PublisherKeys.Key]
    }

    func verify(_ data: Data, accepted: AcceptedKeys?, now: Date) throws -> PublisherKeys {
        let payload = try SignedFile.open(data, maxBytes: Self.maxBytes, context: Self.context) { keys[$0] }
        guard let list = try? JSONDecoder().decode(List.self, from: payload) else { throw UpdateReleaseError.malformed }
        func check(_ condition: Bool, _ what: String) throws {
            guard condition else { throw UpdateReleaseError.invalid(what) }
        }
        try check(list.epoch > 0 && list.releaseFloor >= 0, "epoch")
        // An empty list is allowed: it stops all updates.
        try check(list.keys.count <= Self.maxKeys, "too many keys")
        try check(Set(list.keys.map(\.id)).count == list.keys.count, "repeated key name")
        try check(Set(list.keys.map(\.publicKey)).count == list.keys.count, "repeated key")
        for key in list.keys {
            try check(key.publicKey.count == 32 && !key.id.isEmpty && !key.channels.isEmpty, "key")
            try check(key.validFrom < key.validUntil, "key dates")
            try check(!keys.values.contains(key.publicKey), "root used as a release key")
        }
        guard list.expiresAt > now else { throw UpdateReleaseError.keysExpired }
        let result = AcceptedKeys(epoch: list.epoch, digest: updateHex(SHA256.hash(data: payload)),
                                  publishers: Set(list.keys.map(\.fingerprint)), releaseFloor: list.releaseFloor, file: data)
        try result.follow(accepted)
        return PublisherKeys(accepted: result, expiresAt: list.expiresAt, keys: list.keys)
    }
}

extension AcceptedKeys {
    func follow(_ earlier: AcceptedKeys?) throws {
        guard let earlier else { return }
        guard epoch >= earlier.epoch else { throw UpdateReleaseError.rollback }
        guard epoch > earlier.epoch || digest == earlier.digest else { throw UpdateReleaseError.conflictingRelease }
    }
}
