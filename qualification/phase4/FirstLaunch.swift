import CryptoKit
import Foundation

enum FirstLaunchError: Error, Equatable {
    case unreadable      // Damaged, too large, or not in this form.
    case notFromSetup    // Not signed by the Setup that made this copy.
    case otherCopy       // For another attempt or another app.
    case expired         // Too old, from the future, or open for too long.
}

// The first time Continuum opens after Setup installed it, it says what it is.
// Setup asks with a file in Continuum's Documents, and gets a file back.
//
// Continuum doesn't judge anything here. It reports what it finds in itself, also
// if that is wrong or missing, and never repeats what it was asked. An app's word
// about itself is not proof of who signed it: FIRST_LAUNCH.md says what Setup
// may conclude from it.
//
// Offline contract. Nothing uses it yet, and nothing here reads a real app.
enum FirstLaunch {
    static let context = Data("Continuum first launch challenge v1\n".utf8)
    static let maxBytes = 64 * 1024
    static let longest = 3600       // Seconds that a question may stay open.
    static let skew = 300

    // What Setup put into the signed Info.plist. Not a secret: only the public
    // half of a key that Setup made for this one attempt.
    struct Marker: Codable, Equatable {
        let attempt: UUID
        let key: Data
    }

    // Seconds since 1970. It doesn't say what Setup expects, except for whom it is.
    struct Challenge: Codable, Equatable {
        let schema: Int
        let attempt: UUID
        let nonce: Data
        let identifier: String
        let issued: Int
        let until: Int
    }

    // What is really there: hashes, never the profile or certificate itself.
    struct Part: Codable, Equatable {
        let identifier: String
        let team: String
        let certificate: String     // SHA-256 of the one that signed it.
        let code: String            // cdhash
        let groups: [String]
        let profile: String         // SHA-256 of embedded.mobileprovision.
        let until: Int
    }

    struct Observed: Equatable {
        let identifier: String      // Of the running app, as iOS tells it.
        let sequence: Int           // The release it was made from, from its Info.plist.
        let release: String
        let os: String
        let build: String
        let boot: String
        let parts: [UpdateRole: Part]
    }

    private struct Answer: Encodable {
        let schema = 1
        let attempt: String
        let nonce: Data
        let challenge: String       // SHA-256 of the question's exact bytes.
        let identifier: String
        let sequence: Int
        let release: String
        let os: String
        let build: String
        let boot: String
        let parts: [String: Part]
    }

    // The same question gives the same answer, so a lost one can be written again.
    static func answer(_ file: Data, marker: Marker, observed: Observed, now: Date) throws -> Data {
        guard file.count <= maxBytes, let signed = try? JSONDecoder().decode(SignedFile.self, from: file) else { throw FirstLaunchError.unreadable }
        guard signed.keyID == marker.attempt.uuidString, let key = try? Curve25519.Signing.PublicKey(rawRepresentation: marker.key),
              key.isValidSignature(signed.signature, for: context + signed.payload) else { throw FirstLaunchError.notFromSetup }
        guard let asked = try? JSONDecoder().decode(Challenge.self, from: signed.payload), asked.schema == 1, asked.nonce.count == 32 else { throw FirstLaunchError.unreadable }
        guard asked.attempt == marker.attempt, asked.identifier == observed.identifier else { throw FirstLaunchError.otherCopy }
        let time = now.timeIntervalSince1970
        // Neither is below zero before they are subtracted, so that can't overflow.
        guard asked.issued >= 0, asked.issued < asked.until, asked.until - asked.issued <= longest, Double(asked.issued) <= time + Double(skew), time < Double(asked.until) else {
            throw FirstLaunchError.expired
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Answer(attempt: marker.attempt.uuidString, nonce: asked.nonce, challenge: updateHex(SHA256.hash(data: signed.payload)),
                                         identifier: observed.identifier, sequence: observed.sequence, release: observed.release, os: observed.os,
                                         build: observed.build, boot: observed.boot,
                                         parts: Dictionary(uniqueKeysWithValues: observed.parts.map { ($0.key.rawValue, $0.value) })))
    }
}
