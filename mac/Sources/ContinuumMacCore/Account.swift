import CryptoKit
import Foundation
import Security

// The account side, read only. A snapshot is what an inventory read found; readiness says what a plan still needs, in
// words, and never answers a shortage by revoking, deleting or creating anything: each of those is the owner's own
// separate decision, outside this file. The only real backend so far is none: SimulatedAccount is for the window and
// tests, and says so.

public enum KeyMatch: String, Equatable, Sendable { case matches, different, noKeyHere, unknown }

public struct CertificateSummary: Equatable, Sendable {
    public let fingerprint: String         // SHA-256 of the certificate.
    public let commonName: String?
    public let notAfter: Date?
    public let key: KeyMatch

    public init(fingerprint: String, commonName: String?, notAfter: Date?, key: KeyMatch) {
        (self.fingerprint, self.commonName, self.notAfter, self.key) = (fingerprint, commonName, notAfter, key)
    }
}

public struct AccountSnapshot: Equatable, Sendable {
    public var complete: Bool              // Every list was read in full. If not, nothing is concluded from it.
    public var appIDsLeft: Int?
    public var certificates: [CertificateSummary]
    public var deviceRegistered: Bool?
    public var simulated: Bool

    public init(complete: Bool, appIDsLeft: Int?, certificates: [CertificateSummary], deviceRegistered: Bool?, simulated: Bool) {
        (self.complete, self.appIDsLeft, self.certificates, self.deviceRegistered, self.simulated) =
            (complete, appIDsLeft, certificates, deviceRegistered, simulated)
    }
}

public protocol AccountInventory: Sendable {
    func snapshot() throws -> AccountSnapshot          // Reads only.
}

public enum Readiness: Equatable, Sendable {
    case ready(certificate: String)
    case needs([String])
    case unknown(String)
}

public enum AccountPlanning {
    public static let margin: TimeInterval = 24 * 3600

    // A fresh install needs `appIDs` new App IDs and a registered iPhone; an update reuses what is there and needs none.
    public static func readiness(kind: InstallPlan.Kind, appIDs: Int, snapshot s: AccountSnapshot, now: Date) -> Readiness {
        guard s.complete else { return .unknown("The account's lists weren't read in full.") }
        var needs: [String] = []
        let usable = s.certificates.filter { $0.key == .matches && ($0.notAfter.map { $0 > now.addingTimeInterval(margin) } ?? false) }
        if usable.isEmpty {
            needs.append(s.certificates.contains { $0.key == .unknown }
                         ? "Whether a certificate's key is on this Mac isn't known."
                         : "A certificate whose key is on this Mac, valid for more than a day.")
        }
        if kind == .fresh {
            switch s.appIDsLeft {
            case nil: return .unknown("How many App IDs are left isn't known.")
            case let left? where left < appIDs: needs.append("\(appIDs) App IDs; \(left) left. Free App IDs come back as they expire.")
            default: break
            }
            switch s.deviceRegistered {
            case nil: return .unknown("Whether this iPhone is registered isn't known.")
            case false?: needs.append("This iPhone registered with the account, as its own decision.")
            default: break
            }
        }
        if !needs.isEmpty { return .needs(needs) }
        return .ready(certificate: usable.sorted { ($0.notAfter ?? .distantPast) > ($1.notAfter ?? .distantPast) }[0].fingerprint)
    }
}

// Whether a certificate's public key is the public half of a private key: compared as Security framework exports them.
public enum SigningKeyCheck {
    public static func summary(certificateDER der: Data, privateKey: SecKey?) -> CertificateSummary? {
        guard let cert = SecCertificateCreateWithData(nil, der as CFData) else { return nil }
        let fingerprint = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        var name: CFString?
        SecCertificateCopyCommonName(cert, &name)
        return CertificateSummary(fingerprint: fingerprint, commonName: name as String?, notAfter: notAfter(cert),
                                  key: privateKey.map { match(cert, $0) } ?? .noKeyHere)
    }

    static func match(_ cert: SecCertificate, _ key: SecKey) -> KeyMatch {
        guard let certKey = SecCertificateCopyKey(cert), let ours = SecKeyCopyPublicKey(key),
              let a = SecKeyCopyExternalRepresentation(certKey, nil) as Data?,
              let b = SecKeyCopyExternalRepresentation(ours, nil) as Data? else { return .unknown }
        return a == b ? .matches : .different
    }

    static func notAfter(_ cert: SecCertificate) -> Date? {
        let oid = kSecOIDX509V1ValidityNotAfter
        guard let values = SecCertificateCopyValues(cert, [oid] as CFArray, nil) as? [String: Any],
              let entry = values[oid as String] as? [String: Any], let n = entry[kSecPropertyKeyValue as String] as? NSNumber
        else { return nil }
        return Date(timeIntervalSinceReferenceDate: n.doubleValue)
    }
}

// Made-up data, labelled as such wherever it is shown.
public struct SimulatedAccount: AccountInventory {
    public var value: AccountSnapshot

    public init(_ value: AccountSnapshot) { self.value = value }

    public static let example = SimulatedAccount(AccountSnapshot(
        complete: true, appIDsLeft: 7,
        certificates: [CertificateSummary(fingerprint: String(repeating: "0", count: 64), commonName: "Simulated certificate",
                                          notAfter: Date().addingTimeInterval(200 * 24 * 3600), key: .matches),
                       CertificateSummary(fingerprint: String(repeating: "1", count: 64), commonName: "Simulated, key elsewhere",
                                          notAfter: Date().addingTimeInterval(300 * 24 * 3600), key: .noKeyHere)],
        deviceRegistered: true, simulated: true))

    public func snapshot() throws -> AccountSnapshot { value }
}
