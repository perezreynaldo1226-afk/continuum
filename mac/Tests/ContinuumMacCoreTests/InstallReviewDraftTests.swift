import XCTest
@testable import ContinuumMacCore

final class InstallReviewDraftTests: XCTestCase {
    func testSelectionIsLocalOnlyAndRouteSwitchClearsDevice() throws {
        var draft = InstallReviewDraft()
        let evidence = try PackageInspection.inspect(data: ZipFixture.good().bytes)
        draft.selectCandidate(evidence)
        draft.replacePresence([USBMuxPresence(reference: "dual", usbCount: 1, wirelessCount: 1)])
        draft.selectDevice("dual")
        XCTAssertTrue(draft.canReviewLocalSelection)
        XCTAssertFalse(draft.liveActionsEnabled)
        draft.selectRoute(.wireless)
        XCTAssertNil(draft.selectedReference)
        draft.selectDevice("dual")
        draft.selectAction(.refresh)
        XCTAssertTrue(draft.canReviewLocalSelection)
        XCTAssertFalse(draft.liveActionsEnabled)
        draft.selectCandidate(nil)
        XCTAssertFalse(draft.canReviewLocalSelection)
    }

    func testAmbiguousOrMissingRouteCannotBeSelectedAndRescanClearsOldChoice() {
        var draft = InstallReviewDraft()
        draft.replacePresence([USBMuxPresence(reference: "bad", usbCount: 2, wirelessCount: 1),
                               USBMuxPresence(reference: "ok", usbCount: 1, wirelessCount: 0),
                               USBMuxPresence(reference: "duplicate", usbCount: 1, wirelessCount: 0),
                               USBMuxPresence(reference: "duplicate", usbCount: 1, wirelessCount: 0)])
        XCTAssertEqual(draft.choices.map(\.reference), ["ok"])
        draft.selectDevice("bad")
        XCTAssertNil(draft.selectedReference)
        draft.selectDevice("ok")
        XCTAssertEqual(draft.selectedReference, "ok")
        draft.replacePresence([USBMuxPresence(reference: "ok", usbCount: 1, wirelessCount: 0)])
        XCTAssertNil(draft.selectedReference)
        draft.selectRoute(.wireless)
        draft.selectDevice("ok")
        XCTAssertNil(draft.selectedReference)
        XCTAssertFalse(draft.liveActionsEnabled)
    }
}
