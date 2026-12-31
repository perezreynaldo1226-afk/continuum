// Real taps on the five-tab prototype (Phase 5, #65): simulator only, unsigned, pretend data.
import XCTest

final class ContinuumUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = arguments
        app.launch()
        return app
    }

    /// Smoke test: tapping the Settings tab shows Settings.
    func testTapSettingsTab() {
        let app = launch()
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.staticTexts["Settings"].waitForExistence(timeout: 10))
    }

    /// Measurement, not a pass/fail: every hittable button under 44 pt in either direction, in each place below.
    /// Visible frames only; the hit-slop tests check enlarged hit areas separately. The system tab bar is left out.
    func testReportSmallTargets() {
        var lines: [String] = []
        func note(_ app: XCUIApplication, _ place: String) {
            sleep(2)
            let bar = app.tabBars.element.exists ? app.tabBars.element.frame : .zero
            for b in app.buttons.allElementsBoundByIndex where b.exists && b.isHittable {
                let f = b.frame
                guard f.width < 44 || f.height < 44, !bar.contains(CGPoint(x: f.midX, y: f.midY)) else { continue }
                let line = String(format: "%@\t%@\t%.0f×%.0f", place, b.label.isEmpty ? b.identifier : b.label, f.width, f.height)
                lines.append(line); print("SMALL-TARGET\t" + line)
            }
        }
        var app = launch(["-fixture", "Shared expired"])
        for tab in ["Library", "Discover", "Activity", "Ecosystem", "Settings"] { app.tabBars.buttons[tab].tap(); note(app, tab) }
        app.tabBars.buttons["Library"].tap()
        app.buttons["Atlas, needs renewal"].tap(); note(app, "Library › blocked sheet")
        app.terminate()

        app = launch(["-fixture", "Healthy"])
        note(app, "Library healthy")
        app.terminate()
        // One launch per search field: the keyboard covers the tab bar, so taps on tabs would land on the keyboard.
        for (tab, placeholder) in [("library", "Find an app"), ("discover", "Find an app in your sources"), ("settings", "Search settings")] {
            app = launch(["-fixture", "Healthy", "-tab", tab])
            let f = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", placeholder)).firstMatch
            if f.waitForExistence(timeout: 8) { f.tap(); f.typeText("a"); note(app, tab + " search") }
            else { print("SMALL-TARGET\t\(tab) search\tfield not found: \(app.textFields.allElementsBoundByIndex.map { $0.placeholderValue ?? "?" })") }
            app.terminate()
        }
        app = launch(["-fixture", "Healthy", "-tab", "ecosystem"])
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Share apps or sources'")).firstMatch.tap(); note(app, "Ecosystem › Share")
        app.terminate()

        app = launch(["-fixture", "Status unknown", "-tab", "ecosystem", "-journey", "mac"])
        sleep(4); note(app, "Ecosystem › Mac recovery")

        let report = lines.joined(separator: "\n")
        let attachment = XCTAttachment(string: report); attachment.name = "small-targets"; attachment.lifetime = .keepAlways; add(attachment)
        print("SMALL-TARGETS-BEGIN\n\(report)\nSMALL-TARGETS-END")
    }

    // MARK: - 1B: hit slop. Each taps a point just outside the control's visible frame, inside the 44 pt target.

    /// A tap `gap` points below the element's visible frame.
    func tapBelow(_ e: XCUIElement, gap: CGFloat) {
        let f = e.frame
        e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: 0, dy: f.height / 2 + gap)).tap()
    }

    /// A tap `inset` points inside the element's frame edge, below its centre.
    func tapNearBottom(_ e: XCUIElement, inset: CGFloat) {
        let f = e.frame
        e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: 0, dy: f.height / 2 - inset)).tap()
    }

    func testLibraryClearButtonTarget() {
        let app = launch(["-fixture", "Healthy"])
        let find = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find an app")).firstMatch
        XCTAssertTrue(find.waitForExistence(timeout: 8)); find.tap(); find.typeText("at")
        let clear = app.buttons["Clear"]; XCTAssertTrue(clear.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(clear.frame.width, 44); XCTAssertGreaterThanOrEqual(clear.frame.height, 44)
        tapNearBottom(clear, inset: 3)                   // 19 pt below the glyph's centre: outside the old reach.
        let left = find.value as? String ?? ""
        XCTAssertTrue(left.isEmpty || left == "Find an app", "a tap near the target's edge should clear; field holds \(left)")
    }

    func testStatusLineTarget() {
        let app = launch(["-fixture", "Healthy"])
        let line = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'All 12 app signatures ready'")).firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 8))
        XCTAssertGreaterThanOrEqual(line.frame.height, 44)
        tapNearBottom(line, inset: 3)
        XCTAssertTrue(app.navigationBars["Signing"].waitForExistence(timeout: 5))
    }

    func testShowRecoveryHitSlop() {
        let app = launch(["-fixture", "Shared expired"])
        let show = app.buttons["Show Recovery"]; XCTAssertTrue(show.waitForExistence(timeout: 8))
        tapBelow(show, gap: 6)
        XCTAssertTrue(app.staticTexts["Apps inside Continuum"].waitForExistence(timeout: 5), "a tap 6 pt below Show Recovery should open recovery")
    }

    func testBlockedSheetButtonsAreFullSize() {
        let app = launch(["-fixture", "Shared expired"])
        let atlas = app.buttons["Atlas, needs renewal"]; XCTAssertTrue(atlas.waitForExistence(timeout: 8)); atlas.tap()
        for name in ["View Details", "Close"] {
            let b = app.buttons[name]; XCTAssertTrue(b.waitForExistence(timeout: 5))
            XCTAssertGreaterThanOrEqual(b.frame.height, 44, "\(name) is \(b.frame.height) pt tall")
        }
        let close = app.buttons["Close"]; tapNearBottom(close, inset: 3)
        XCTAssertFalse(app.buttons["View Details"].waitForExistence(timeout: 2), "a tap near Close's edge should close the sheet")
    }

    // MARK: - 1B: rapid taps register; no animation blocks the next one.

    func testRapidTapsAllRegister() {
        let app = launch(["-fixture", "Healthy"])
        let names = ["Atlas", "Notebook", "Orbit", "Reader", "Studio"]
        XCTAssertTrue(app.buttons["Atlas"].waitForExistence(timeout: 8))
        for n in names { app.buttons[n].tap() }
        XCTAssertTrue(app.staticTexts["Opened Studio (simulated: nothing really opened)"].waitForExistence(timeout: 3),
                      "the last of five quick taps should be the one that registered last")
    }

    // MARK: - 1B: Apple's hit-region audit, reported (not failed), at default and accessibility text.

    /// Apple's hit-region audit. Library issues fail the test; other tabs' issues are reported for their owner.
    @discardableResult func audit(_ app: XCUIApplication, _ place: String) -> Int {
        var count = 0
        do {
            try app.performAccessibilityAudit(for: [.hitRegion]) { issue in
                count += 1
                print("AUDIT\t\(place)\t\(issue.element?.label ?? "?")\t\(issue.compactDescription)")
                return true
            }
        } catch { print("AUDIT\t\(place)\terror \(error)") }
        return count
    }

    func testHitRegionAudit() {
        var issues = 0
        for (place, args) in [("Library expired", ["-fixture", "Shared expired"]), ("Library healthy", ["-fixture", "Healthy"]),
                              ("Library expired, AX text", ["-fixture", "Shared expired", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])] {
            let app = launch(args); issues += audit(app, place); app.terminate()
        }
        let app = launch(["-fixture", "Shared expired"])
        for tab in ["Discover", "Activity", "Ecosystem", "Settings"] { app.tabBars.buttons[tab].tap(); sleep(2); audit(app, tab) }
        XCTAssertEqual(issues, 0, "the Library should pass Apple's hit-region audit")
    }

    // MARK: - Measurement: how far outside its visible frame a tap still lands, for the small controls.

    func testProbeEffectiveHitArea() {
        for gap in [4, 10, 16, 22] as [CGFloat] {
            var app = launch(["-fixture", "Healthy"])
            let line = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'All 12 app signatures ready'")).firstMatch
            _ = line.waitForExistence(timeout: 8); tapBelow(line, gap: gap)
            print("PROBE\tstatus line\tbelow \(Int(gap))\t\(app.navigationBars["Signing"].waitForExistence(timeout: 2) ? "hit" : "miss")")
            app.terminate()

            app = launch(["-fixture", "Shared expired"])
            let show = app.buttons["Show Recovery"]; _ = show.waitForExistence(timeout: 8); tapBelow(show, gap: gap)
            print("PROBE\tShow Recovery\tbelow \(Int(gap))\t\(app.staticTexts["Apps inside Continuum"].waitForExistence(timeout: 2) ? "hit" : "miss")")
            app.terminate()

            app = launch(["-fixture", "Healthy"])
            let find = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find an app")).firstMatch
            _ = find.waitForExistence(timeout: 8); find.tap(); find.typeText("at")
            let clear = app.buttons["Clear"]; _ = clear.waitForExistence(timeout: 5); tapBelow(clear, gap: gap)
            let left = find.value as? String ?? ""
            print("PROBE\tClear\tbelow \(Int(gap))\t\(left.isEmpty || left == "Find an app" ? "hit" : "miss")")
            app.terminate()
        }
    }

    // MARK: - Evidence for press feedback: a real press on Atlas, recorded from outside the test (see README).

    func testPressAndHoldTile() {
        let app = launch(["-fixture", "Healthy"])
        let atlas = app.buttons["Atlas"]; XCTAssertTrue(atlas.waitForExistence(timeout: 8))
        sleep(3)                                          // A still start for the recording.
        print("PRESS-START \(Date().timeIntervalSince1970)")
        atlas.press(forDuration: 0.35)                    // Shorter than the context menu's hold.
        print("PRESS-END \(Date().timeIntervalSince1970)")
        sleep(2)
    }

    // MARK: - Screens the 1B changes touch, saved for a pixel comparison when SNAP_DIR is set.

    func save(_ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["SNAP_DIR"] else { return }
        sleep(2)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
    }

    func testSnapshotsForComparison() throws {
        guard ProcessInfo.processInfo.environment["SNAP_DIR"] != nil else { throw XCTSkip("SNAP_DIR not set") }
        var app = launch(["-fixture", "Shared expired"])
        let atlas = app.buttons["Atlas, needs renewal"]; XCTAssertTrue(atlas.waitForExistence(timeout: 8)); atlas.tap()
        XCTAssertTrue(app.buttons["View Details"].waitForExistence(timeout: 5)); save("blocked-sheet")
        app.terminate()
        app = launch(["-fixture", "Healthy"])
        let find = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find an app")).firstMatch
        XCTAssertTrue(find.waitForExistence(timeout: 8)); find.tap(); find.typeText("at")
        XCTAssertTrue(app.buttons["Clear"].waitForExistence(timeout: 5)); save("search-clear")
        app.terminate()
        app = launch(["-fixture", "Healthy", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])
        _ = app.buttons["Atlas"].waitForExistence(timeout: 8); save("library-ax-healthy")
    }

    // MARK: - Typing by tapping keys, as a person does: the keyboard must not switch to capitals mid-word.

    func testTypingByKeysStaysLowercase() {
        let app = launch(["-fixture", "Healthy"])
        let find = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find an app")).firstMatch
        XCTAssertTrue(find.waitForExistence(timeout: 8)); find.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let first = app.keys["a"].exists ? "a" : "A"      // The keyboard may start in capitals; that's iOS's choice.
        app.keys[first].tap()
        for k in ["t", "l"] {
            XCTAssertTrue(app.keys[k].waitForExistence(timeout: 3), "after typing, the keyboard should offer lowercase \(k)")
            app.keys[k].tap()
        }
        XCTAssertEqual((find.value as? String)?.lowercased(), "atl")
        XCTAssertTrue(app.buttons["Atlas"].waitForExistence(timeout: 3), "the search should find Atlas")
    }

    // MARK: - 1C: plural forms come from the packaged Library catalog. Without it the text would read "1 apps aren't affected".

    func text(_ app: XCUIApplication, _ words: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", words)).firstMatch
    }

    func testPluralsFromPackagedCatalog() {
        var app = launch(["-fixture", "Shared expired"])
        XCTAssertTrue(text(app, "11 apps need renewal").waitForExistence(timeout: 8))
        XCTAssertTrue(text(app, "1 app isn't affected").exists, "the catalog's singular form should be used")
        XCTAssertFalse(text(app, "1 apps aren't affected").exists)
        app.buttons["Atlas, needs renewal"].tap()
        XCTAssertTrue(text(app, "This app works through Continuum's signature, like 10 other apps here.").waitForExistence(timeout: 5))
        app.terminate()
        app = launch(["-fixture", "One app expired"])
        let single = app.descendants(matching: .any).matching(NSPredicate(format: "label ENDSWITH ' needs renewal'")).firstMatch
        XCTAssertTrue(single.waitForExistence(timeout: 8))
        XCTAssertTrue(text(app, "Your other 11 apps aren't affected").exists)
    }

    // MARK: - 1C: at the largest text size the blocked sheet opens full height and every button can be reached.

    func testBlockedSheetAtLargestText() {
        let app = launch(["-fixture", "Shared expired", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        let atlas = app.buttons["Atlas, needs renewal"]; XCTAssertTrue(atlas.waitForExistence(timeout: 8)); atlas.tap()
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 5))
        for name in ["Show Recovery", "View Details", "Close"] {
            // The banner behind the sheet has its own Show Recovery; only the sheet's can be reached.
            func reachable() -> XCUIElement? {
                app.buttons.matching(NSPredicate(format: "label == %@", name)).allElementsBoundByIndex.first { $0.isHittable }
            }
            var tries = 0
            while reachable() == nil && tries < 4 { app.swipeUp(); tries += 1 }
            guard let b = reachable() else { XCTFail("\(name) should be reachable at the largest text size"); continue }
            XCTAssertGreaterThanOrEqual(b.frame.height, 44, "\(name) is \(b.frame.height) pt tall")
        }
        app.buttons.matching(NSPredicate(format: "label == 'Close'")).allElementsBoundByIndex.first { $0.isHittable }?.tap()
        XCTAssertFalse(app.buttons["View Details"].waitForExistence(timeout: 2), "Close should close the sheet")
    }
}
