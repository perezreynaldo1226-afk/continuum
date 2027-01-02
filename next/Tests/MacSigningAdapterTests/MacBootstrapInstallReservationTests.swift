#if os(macOS)
import ContinuumCore
import Foundation
@testable import MacSigningAdapter
import XCTest

final class MacBootstrapInstallReservationTests: XCTestCase {
    func testToolSuccessAloneDoesNotClaimInstalled() {
        let review = MacBootstrapInstallReview(identifier: "org.continuum.next.ABCDE12345", version: "1.0", build: "1",
            digest: PackageDigest(size: 123, sha256: String(repeating: "a", count: 64)),
            device: DeviceRecord.ID(UUID().uuidString), reviewedAt: Date())
        let result = MacBootstrapInstallResult(toolReportedSuccess: true, observation: nil, routeObservedAfter: false)
        let message = MacBootstrapSigning.installObservationMessage(result, expected: review)
        XCTAssertTrue(message.contains("reported success"))
        XCTAssertTrue(message.contains("not confirmed"))
        XCTAssertTrue(message.contains("Do not retry"))
    }

    func testAttemptCannotBeRepeatedForSameNewIdentifierAndDevice() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = DeviceRecord.ID(UUID().uuidString)
        let identifier = "org.continuum.next.ABCDE12345"
        XCTAssertFalse(try MacBootstrapSigning.hasInstallReservation(device: device, identifier: identifier, directory: directory))
        try MacBootstrapSigning.reserveInstall(device: device, identifier: identifier, directory: directory)
        XCTAssertTrue(try MacBootstrapSigning.hasInstallReservation(device: device, identifier: identifier, directory: directory))
        XCTAssertThrowsError(try MacBootstrapSigning.reserveInstall(device: device, identifier: identifier, directory: directory))
        XCTAssertThrowsError(try MacBootstrapSigning.reserveInstall(device: DeviceRecord.ID(device.value.lowercased()), identifier: identifier, directory: directory))
        XCTAssertThrowsError(try MacBootstrapSigning.reserveInstall(device: device, identifier: "org.continuum.old", directory: directory))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
    }
}
#endif
