import Foundation

/// Wire contract for a user-initiated one-time signing-identity handoff.
/// JSON uses Foundation's default Date and Data encodings. Never include the
/// password, private key bytes or Apple credentials in the request or receipt.
public struct IdentityHandoffRequest: Codable, Equatable, Sendable {
    public let schema: Int
    public let requestID: UUID
    public let identifier: String
    public let certificateSHA1: String
    public let profileSHA256: String
    public let challenge: Data
    public let createdAt: Date
    public let expiresAt: Date

    public init(requestID: UUID, identifier: String, certificateSHA1: String, profileSHA256: String,
                challenge: Data, createdAt: Date, expiresAt: Date) {
        self.schema = 1
        self.requestID = requestID
        self.identifier = identifier
        self.certificateSHA1 = certificateSHA1
        self.profileSHA256 = profileSHA256
        self.challenge = challenge
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public var stagedFilename: String { "continuum-handoff-\(requestID.uuidString.lowercased()).p12" }
    public var receiptFilename: String { "continuum-handoff-\(requestID.uuidString.lowercased()).receipt.json" }

    public func valid(at now: Date) -> Bool {
        schema == 1 && identifier.hasPrefix("org.continuum.next.sentinel.") && identifier.utf8.count <= 155 &&
        identifier.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 } &&
        Self.isHex(certificateSHA1, length: 40) && Self.isHex(profileSHA256, length: 64) &&
        challenge.count == 32 && createdAt.timeIntervalSinceReferenceDate.isFinite &&
        expiresAt.timeIntervalSinceReferenceDate.isFinite && createdAt <= now.addingTimeInterval(30) &&
        expiresAt > now && expiresAt > createdAt && expiresAt.timeIntervalSince(createdAt) <= 300
    }

    public static func isHex(_ text: String, length: Int) -> Bool {
        text.utf8.count == length && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// Created by the receiver only after importing and using the selected key,
/// verifying local storage attributes, and removing its encrypted staging file.
/// The RSA signature proves key possession; storage and removal are app reports.
public struct IdentityHandoffReceipt: Codable, Equatable, Sendable {
    public let schema: Int
    public let requestID: UUID
    public let pkcs12SHA256: String
    public let deviceOnlyStorage: Bool
    public let stagingRemoved: Bool
    public let signature: Data

    public init(requestID: UUID, pkcs12SHA256: String, deviceOnlyStorage: Bool, stagingRemoved: Bool, signature: Data) {
        self.schema = 1
        self.requestID = requestID
        self.pkcs12SHA256 = pkcs12SHA256
        self.deviceOnlyStorage = deviceOnlyStorage
        self.stagingRemoved = stagingRemoved
        self.signature = signature
    }

    /// UTF-8, exact field order, lowercase UUID/hex, base64 challenge, LF including
    /// the trailing LF. Sign these bytes with RSA PKCS#1 v1.5 SHA-256.
    public func proofMessage(for request: IdentityHandoffRequest) -> Data {
        Data([
            "Continuum identity handoff v1", request.requestID.uuidString.lowercased(),
            request.identifier, request.certificateSHA1, request.profileSHA256,
            request.challenge.base64EncodedString(), pkcs12SHA256,
            deviceOnlyStorage ? "device-only" : "not-device-only",
            stagingRemoved ? "removed" : "not-removed", ""
        ].joined(separator: "\n").utf8)
    }
}
