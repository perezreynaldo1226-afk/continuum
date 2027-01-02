#if os(macOS)
import XCTest
import MacSigningAdapter
import ContinuumCore

final class MacAccountTransportTests: XCTestCase {
    func testProfileReservationCannotBeRepeated() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let digest = PackageDigest(size: 1, sha256: String(repeating: "a", count: 64))
        try MacAccountRenewal.reserve(oldProfile: digest, directory: folder)
        XCTAssertThrowsError(try MacAccountRenewal.reserve(oldProfile: digest, directory: folder))
        XCTAssertThrowsError(try MacAccountRenewal.reserve(oldProfile: PackageDigest(size: 1, sha256: "../bad"), directory: folder))
    }

    func testExactLocalAndAppleOriginsOnly() throws {
        let transport = try MacAccountTransport(port: 6971)
        func url(_ text: String) -> URL { URL(string: text)! }
        XCTAssertTrue(transport.allows(url("http://127.0.0.1:6971/v3/client_info")))
        XCTAssertTrue(transport.allows(url("http://127.0.0.1:6971/v3/get_headers")))
        XCTAssertTrue(transport.allows(url("ws://127.0.0.1:6971/v3/provisioning_session"), channel: true))
        XCTAssertTrue(transport.allows(url("https://gsa.apple.com/grandslam/GsService2")))
        for bad in ["http://localhost:6971/v3/client_info", "http://127.0.0.1:6972/v3/client_info",
                    "http://127.0.0.1:6971/v1/get_headers", "http://127.0.0.1:6971/v3/get_headers?x=1",
                    "https://gsa.apple.com.example.com/", "http://gsa.apple.com/", "https://gsa.apple.com:8443/",
                    "https://user@gsa.apple.com/", "https://gsa.apple.com/#x"] {
            XCTAssertFalse(transport.allows(url(bad)), bad)
        }
        XCTAssertFalse(transport.allows(url("ws://127.0.0.1:6971/v3/client_info"), channel: true))
        XCTAssertFalse(transport.allows(url("ws://127.0.0.1:6971/v3/provisioning_session")))
        XCTAssertThrowsError(try MacAccountTransport(port: 0))
    }
}
#endif
