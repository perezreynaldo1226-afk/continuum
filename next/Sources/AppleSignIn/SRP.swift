// Continuum's SRP-6a client for signing in to an Apple Account: RFC 5054's 2048-bit group with SHA-256.
// Apple's variant differs from textbook SRP in three ways we learned while getting the old Setup to sign in
// (studying BariStore 1.7.5, MIT): the account name is left out of x; H(g) in the proof uses g padded to the
// group's width; and B is hashed exactly as Apple sent it. Everything else is RFC 5054.

import CryptoKit
import Foundation

public enum SRPError: Error, Equatable {
    case badServerValue
    case serverProofMismatch
}

public struct SRPSession: Sendable {
    public let key: [UInt8]           // K
    public let clientProof: [UInt8]   // M1, sent to Apple
    public let serverProof: [UInt8]   // M2, expected from Apple
    public let premaster: [UInt8]     // S, minimal bytes: GrandSlam keys its session data from it

    /// Apple's M2 must match, compared in constant time.
    public func verify(serverProof proof: [UInt8]) throws {
        guard proof.count == serverProof.count else { throw SRPError.serverProofMismatch }
        var difference: UInt8 = 0
        for (x, y) in zip(proof, serverProof) { difference |= x ^ y }
        guard difference == 0 else { throw SRPError.serverProofMismatch }
    }
}

public struct SRPClient {
    static let n = BigUInt(hex:
        "AC6BDB41324A9A9BF166DE5E1389582FAF72B6651987EE07FC3192943DB56050" +
        "A37329CBB4A099ED8193E0757767A13DD52312AB4B03310DCD7F48A9DA04FD50" +
        "E8083969EDB767B0CF6095179A163AB3661A05FBD5FAAAE82918A9962F0B93B8" +
        "55F97993EC975EEAA80D740ADBF4FF747359D041D5C33EA71D281E446B14773B" +
        "CA97B43A23FB801676BD207A436C6481F1D2B9078717461A5B9D32E688F87748" +
        "544523B524B0D57D5EA77A2775D2ECFA032CFBDBF52FB3786160279004E57AE6" +
        "AF874E7303CE53299CCC041C7BC308D82A5698F3A8D0C38271AE35F8E9DBFBB6" +
        "94B5C803D89F7AE435DE236D525F54759B65E372FCD68EF20FA7111F9E4AFF73")!
    static let g = BigUInt(2)
    static let width = 256

    private let a: BigUInt
    private let bigA: BigUInt

    /// A new random secret, redrawn until A fills the whole width (so padded and minimal A agree).
    public init() {
        while true {
            var bytes = [UInt8](repeating: 0, count: 32)
            precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
            if let client = SRPClient(secret: bytes) { self = client; return }
        }
    }

    /// Tests only: a given secret a; nil unless A fills the width.
    init?(secret: [UInt8]) {
        let a = BigUInt(bigEndian: secret)
        let bigA = Self.g.power(a, modulo: Self.n)
        guard bigA.minimalBytes.count == Self.width else { return nil }
        self.a = a; self.bigA = bigA
    }

    /// A, sent to Apple in the first step.
    public var publicValue: [UInt8] { bigA.minimalBytes }

    static func hash(_ parts: [UInt8]...) -> [UInt8] {
        var h = SHA256()
        for p in parts { h.update(data: p) }
        return Array(h.finalize())
    }

    static func pad(_ v: BigUInt) -> [UInt8] { v.bytes(count: width)! }

    /// x = H(s | H(":" | P)), where P is what Apple's protocol ("s2k" or "s2k_fo") made of the password.
    static func x(salt: [UInt8], password: [UInt8]) -> BigUInt {
        BigUInt(bigEndian: hash(salt, hash(Array(":".utf8), password)))
    }

    /// The session from Apple's salt and B. `user` is the account name as sent; `password` the derived password.
    public func process(user: String, salt: [UInt8], serverPublic: [UInt8], password: [UInt8]) throws -> SRPSession {
        let n = Self.n
        let bigB = BigUInt(bigEndian: serverPublic)
        guard !(bigB % n).isZero, serverPublic.count <= Self.width else { throw SRPError.badServerValue }
        let k = BigUInt(bigEndian: Self.hash(n.minimalBytes, Self.pad(Self.g)))
        let u = BigUInt(bigEndian: Self.hash(Self.pad(bigA), Self.pad(bigB)))
        guard !u.isZero else { throw SRPError.badServerValue }
        let x = Self.x(salt: salt, password: password)
        let kv = (k * Self.g.power(x, modulo: n)) % n
        let base = ((bigB % n) + n - kv) % n
        let s = base.power(a + u * x, modulo: n)
        let premaster = s.minimalBytes
        let key = Self.hash(premaster)
        let hn = Self.hash(n.minimalBytes), hg = Self.hash(Self.pad(Self.g))
        let xor = zip(hn, hg).map { $0 ^ $1 }
        let m1 = Self.hash(xor, Self.hash(Array(user.utf8)), salt, bigA.minimalBytes, serverPublic, key)
        let m2 = Self.hash(bigA.minimalBytes, m1, key)
        return SRPSession(key: key, clientProof: m1, serverProof: m2, premaster: premaster)
    }
}
