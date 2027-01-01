#if os(macOS)
import XCTest
@testable import ConnectEngine

final class WirelessTrialGateTests: XCTestCase {
    func testOnlySuccessfulObservationWithoutUSBAllowsWirelessTrial() {
        XCTAssertTrue(WirelessTrialGate.cableFree(.observed([])))
        XCTAssertTrue(WirelessTrialGate.cableFree(.observed([USBMuxPresence(reference: "fixture", usbCount: 0, wirelessCount: 1)])))
        XCTAssertFalse(WirelessTrialGate.cableFree(.observed([USBMuxPresence(reference: "fixture", usbCount: 1, wirelessCount: 1)])))
        XCTAssertFalse(WirelessTrialGate.cableFree(.timedOut))
        XCTAssertFalse(WirelessTrialGate.cableFree(.unavailable))
        XCTAssertFalse(WirelessTrialGate.cableFree(.malformed))
    }
}
#endif
