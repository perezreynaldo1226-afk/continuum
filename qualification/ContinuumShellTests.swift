import Foundation

// Tests for the Library's reading of Continuum's own profile (LiveContainer_Continuum_Shell.patch), on recorded files.
@main
struct ContinuumShellTests {
    enum Failure: Error { case assertion(String) }
    static func require(_ condition: Bool, _ name: String) throws {
        guard condition else { throw Failure.assertion(name) }
        print("PASS: " + name)
    }

    static func profile(_ body: String) -> Data {
        Data(("\u{30}\u{82}binary CMS header<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>" + body
              + "</dict></plist>\u{a0}signature bytes").utf8)
    }

    static func main() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let later = "<key>ExpirationDate</key><date>2033-05-20T00:00:00Z</date>"
        let earlier = "<key>ExpirationDate</key><date>2033-05-17T00:00:00Z</date>"
        if case .ready(let until) = EngineSignature.parse(profile(later), now: now) {
            try require(until > now, "a later expiry is ready, until that date")
        } else { throw Failure.assertion("a later expiry is ready") }
        if case .expired = EngineSignature.parse(profile(earlier), now: now) { print("PASS: an earlier expiry is expired") }
        else { throw Failure.assertion("an earlier expiry is expired") }
        try require(EngineSignature.parse(profile("<key>Name</key><string>x</string>"), now: now) == .unknown, "no date: unknown")
        try require(EngineSignature.parse(profile("<key>ExpirationDate</key><string>tomorrow</string>"), now: now) == .unknown, "not a date: unknown")
        try require(EngineSignature.parse(Data("no plist at all".utf8), now: now) == .unknown, "no plist: unknown")
        try require(EngineSignature.parse(Data("<?xml version=\"1.0\"?><plist><dict>".utf8), now: now) == .unknown, "cut off: unknown")
        try require(EngineSignature.read(profile: nil, now: now) == .unknown, "no profile: unknown")
        try require(EngineSignature.read(profile: URL(fileURLWithPath: "/nonexistent/embedded.mobileprovision"), now: now) == .unknown,
                    "unreadable profile: unknown")
        try require(EngineSignature.parse(profile(later), now: now).readiness == .ready
                    && EngineSignature.parse(profile(earlier), now: now).readiness == .expired, "readiness follows the state")
    }
}
