import XCTest

/// The real app in the iOS Simulator: the editor starts, Korean typed on the on-screen 두벌식 keyboard is composed as on a
/// device, and the document is saved into the hwpxxx folder, opened again and saved in place.
/// Runs in .github/workflows/ios.yml, which sets the simulator to Korean and afterwards reads the saved files with the
/// rhwp engine (tests/ios-saved-document.mjs). The editor draws the document on a canvas, so its text cannot be read here.
final class EditorSmokeTests: XCTestCase {
    private var app = XCUIApplication()

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        app = XCUIApplication()
    }

    func testTypeKoreanSaveReopenAndSaveInPlace() {
        launchEditor()
        tapPage()
        // 받침 이동 (간 → 가나), 겹받침 분리 (닭 → 달가), 지우기.
        type("ㄱㅏㄴㅏㄷㅏㄹㄱㅏ")
        type("ㅎㅏ")
        deleteKey().tap()
        deleteKey().tap()
        screenshot("1-typed")

        app.typeKey("s", modifierFlags: .command)
        let name = app.webViews.textFields["파일 이름"]
        XCTAssertTrue(name.waitForExistence(timeout: 20), "save dialog\n" + app.debugDescription)
        screenshot("2-save-dialog")
        webButton("저장").tap()
        XCTAssertTrue(waitUntilGone(name, timeout: 20), "saved\n" + app.debugDescription)
        screenshot("3-saved")

        // A second run of the app: open the saved file from the hwpxxx folder, add to it and save it in place.
        app.terminate()
        launchEditor()
        app.typeKey("o", modifierFlags: .command)
        let row = app.webViews.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", ".hwpx")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "open dialog\n" + app.debugDescription)
        screenshot("4-open-dialog")
        row.tap()
        XCTAssertTrue(waitUntilGone(row, timeout: 20), "opened\n" + app.debugDescription)
        waitForEditor()
        tapPage()
        type("ㄲㅡㅌ")
        screenshot("5-reopened-and-typed")
        app.typeKey("s", modifierFlags: .command)
        // Saving in place asks nothing; give the bridge time to write before the workflow reads the files.
        Thread.sleep(forTimeInterval: 5)
        screenshot("6-saved-in-place")
    }

    // MARK: - Helpers

    private func launchEditor() {
        app.launch()
        waitForEditor()
    }

    /// The status bar shows the page count once a document (a blank one at start) is laid out.
    private func waitForEditor() {
        let page = app.webViews.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "1 / 1")).firstMatch
        let ready = page.waitForExistence(timeout: 60)
        screenshot("0-editor")
        XCTAssertTrue(ready, "the editor did not start\n" + app.debugDescription)
    }

    private func tapPage() {
        app.webViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 15), "the on-screen keyboard did not appear\n" + app.debugDescription)
    }

    private func type(_ letters: String) {
        for letter in letters {
            let doubled: [Character: String] = ["ㄲ": "ㄱ", "ㄸ": "ㄷ", "ㅃ": "ㅂ", "ㅆ": "ㅅ", "ㅉ": "ㅈ"]
            if doubled[letter] != nil && !app.keys[String(letter)].exists { shiftKey().tap() }
            let key = app.keys[String(letter)]
            XCTAssertTrue(key.waitForExistence(timeout: 5), "key \(letter)\n" + app.debugDescription)
            key.tap()
        }
    }

    private func firstExisting(_ candidates: [XCUIElement]) -> XCUIElement {
        candidates.first { $0.exists } ?? candidates[0]
    }

    private func deleteKey() -> XCUIElement { firstExisting([app.keys["delete"], app.keys["삭제"], app.keys["지우기"]]) }

    private func shiftKey() -> XCUIElement { firstExisting([app.buttons["shift"], app.keys["shift"], app.buttons["시프트"], app.keys["시프트"]]) }

    private func webButton(_ label: String) -> XCUIElement {
        let all = app.webViews.buttons.matching(NSPredicate(format: "label == %@", label))
        return all.element(boundBy: max(0, all.count - 1))
    }

    private func waitUntilGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter.wait(for: [gone], timeout: timeout) == .completed
    }

    private func screenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
