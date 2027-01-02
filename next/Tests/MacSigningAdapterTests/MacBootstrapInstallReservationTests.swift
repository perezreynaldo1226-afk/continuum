#if os(macOS)
import ContinuumCore
import Foundation
import MacSigningAdapter
import XCTest

final class MacBootstrapInstallReservationTests: XCTestCase {
    func testAttemptCannotBeRepeatedForSameNewIdentifierAndDevice() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = DeviceRecord.ID(UUID().uuidString)
        let identifier = "org.continuum.next.ABCDE12345"
        try MacBootstrapSigning.reserveInstall(device: device, identifier: identifier, directory: directory)
        XCTAssertThrowsError(try MacBootstrapSigning.reserveInstall(device: device, identifier: identifier, directory: directory))
        XCTAssertThrowsError(try MacBootstrapSigning.reserveInstall(device: DeviceRecord.ID(device.value.lowercased()), identifier: identifier, directory: directory))
        XCTAssertThrowsError(try MacBootstrapSigning.reserveInstall(device: device, identifier: "org.continuum.old", directory: directory))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
    }
}
#endif
