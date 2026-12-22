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

        chooseFileMenu("저장")
        let name = app.webViews.textFields["파일 이름"]
        XCTAssertTrue(name.waitForExistence(timeout: 20), "save dialog\n" + app.debugDescription)
        screenshot("2-save-dialog")
        webButton("저장").tap()
        XCTAssertTrue(waitUntilGone(name, timeout: 20), "saved\n" + app.debugDescription)
        screenshot("3-saved")

        // A second run of the app: open the saved file from the hwpxxx folder, add to it and save it in place.
        app.terminate()
        launchEditor()
        chooseFileMenu("열기")
        let row = app.webViews.buttons.matching(NSPredicate(format: "label CONTAINS %@", ".hwpx")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "open dialog\n" + app.debugDescription)
        screenshot("4-open-dialog")
        row.tap()
        XCTAssertTrue(waitUntilGone(row, timeout: 20), "opened\n" + app.debugDescription)
        waitForDocument(".hwpx")
        tapPage()
        type("ㄲㅡㅌ")
        screenshot("5-reopened-and-typed")
        chooseFileMenu("저장")
        // Saving in place asks nothing; give the bridge time to write before the workflow reads the files.
        Thread.sleep(forTimeInterval: 5)
        screenshot("6-saved-in-place")
    }

    /// Command+S while the last syllable typed on the on-screen keyboard is still being composed.
    func testCommandSRightAfterOnScreenTyping() throws {
        launchEditor()
        tapPage()
        type("ㄱㅏㄴ")
        app.typeKey("s", modifierFlags: .command)
        let name = app.webViews.textFields["파일 이름"]
        let opened = name.waitForExistence(timeout: 10)
        screenshot("c1-command-s")
        if !opened { try skipIfCommandKeyWasDropped() }
        XCTAssertTrue(opened, "Command+S right after typing did not open the save dialog\n" + app.debugDescription)
    }

    /// A hardware keyboard (as with an iPad): typing, and the Command and Control shortcuts, in the Korean layout.
    func testHardwareKeyboardShortcuts() throws {
        launchEditor()
        tapPage()
        app.typeKey("r", modifierFlags: [])
        app.typeKey("k", modifierFlags: [])
        screenshot("k1-typed")
        app.typeKey("a", modifierFlags: .command)
        screenshot("k2-command-a")
        app.typeKey("b", modifierFlags: .command)
        screenshot("k3-command-b")
        let name = app.webViews.textFields["파일 이름"]
        app.typeKey("s", modifierFlags: .command)
        let command = name.waitForExistence(timeout: 8)
        screenshot("k4-command-s")
        if !command { try skipIfCommandKeyWasDropped() }
        XCTAssertTrue(command, "Command+S did not open the save dialog\n" + app.debugDescription)
    }

    // MARK: - Helpers

    /// The simulator does not always take typeKey for a hardware keyboard: it then drops the Command key and Command+S arrives as
    /// the plain letter ㄴ. A web page never gets text from a letter typed with Command held, so that letter in the editor's input
    /// tells a simulator run without a hardware keyboard from an app that ignored the shortcut (which still fails the test).
    private func skipIfCommandKeyWasDropped() throws {
        let input = app.webViews.textViews["문서 편집 입력"].firstMatch
        let value = input.exists ? (input.value as? String ?? "") : ""
        try XCTSkipIf(value.hasSuffix("ㄴ"), "the simulator dropped the Command key (the input holds '\(value)')")
    }

    private func launchEditor() {
        app.launch()
        // A recovery draft left by another test is offered before the blank document: leave it for later.
        let later = app.webViews.buttons["나중에"].firstMatch
        if later.waitForExistence(timeout: 15) { later.tap() }
        waitForDocument("새 문서")
        screenshot("0-editor")
    }

    /// The page title is "<file name> - rhwp-studio" once a document is open (before that only the static title is there).
    private func waitForDocument(_ name: String) {
        let page = app.webViews.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", name, " - ")).firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 90), "no open document '\(name)'\n" + app.debugDescription)
        // The title comes just before the first page is painted.
        Thread.sleep(forTimeInterval: 3)
    }

    /// 파일 menu > item, as a finger does it (the on-screen keyboard may stay up).
    private func chooseFileMenu(_ item: String) {
        let menu = app.webViews.staticTexts["파일"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 10), "file menu\n" + app.debugDescription)
        menu.tap()
        let entry = app.webViews.staticTexts[item].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 10), "menu item \(item)\n" + app.debugDescription)
        entry.tap()
    }

    /// Taps the page until the keyboard comes up: a tap while the first page is still being prepared only sets the focus.
    private func tapPage() {
        for _ in 0..<3 {
            app.webViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap()
            if app.keyboards.keys.firstMatch.waitForExistence(timeout: 8) { return }
            screenshot("no-keyboard-yet")
        }
        XCTFail("the on-screen keyboard did not appear\n" + app.debugDescription)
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
