#if os(macOS)
import XCTest

/// Find and Replace in a Markdown note on the Mac, on an isolated Debug vault (JET_UI_TEST_VAULT):
/// Command-F opens the find bar over the note, and Replace All changes every match in the saved text.
final class MarkdownFindTests: XCTestCase {
    private var app: XCUIApplication!
    private let vault = UUID()

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["JET_UI_TEST_VAULT"] = vault.uuidString
        app.launch()
    }

    override func tearDownWithError() throws {
        if let testRun, !testRun.hasSucceeded {
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.lifetime = .keepAlways
            add(screenshot)
            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.lifetime = .keepAlways
            add(hierarchy)
        }
        app.terminate()
        removeUITestVault(vault)
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private var editor: XCUIElement { element("markdown-editor") }
    /// The find bar's field (the sidebar has a search field of its own).
    private var findField: XCUIElement {
        app.searchFields.matching(NSPredicate(format: "placeholderValue != %@", "Search notes or #tags")).firstMatch
    }

    /// Types into the find field, replacing the last search (the find bar remembers it).
    private func search(_ field: XCUIElement, _ string: String) {
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(string)
    }

    private func openRoot() {
        let row = element("vault-row-Root.md")
        XCTAssertTrue(row.waitForExistence(timeout: 15), app.debugDescription)
        row.click()
        XCTAssertTrue(editor.waitForExistence(timeout: 5), app.debugDescription)
        editor.click()
        editor.typeKey(.downArrow, modifierFlags: .command)
        editor.typeText("\napple pear apple\n")
    }

    func testCommandFFindsInTheNote() {
        openRoot()
        app.typeKey("f", modifierFlags: .command)
        let field = findField
        XCTAssertTrue(field.waitForExistence(timeout: 5), "Command-F opens the find bar\n" + app.debugDescription)
        search(field, "pear")
        field.typeKey(.return, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
        // Typing replaces the found word, so the match was selected in the note.
        editor.typeText("plum")
        // (The line starts a sentence, so it may have been capitalized as it was typed.)
        let found = NSPredicate(format: "value CONTAINS[c] %@", "apple plum apple")
        let result = XCTWaiter.wait(for: [expectation(for: found, evaluatedWith: editor)], timeout: 5)
        XCTAssertEqual(result, .completed, "The found word was selected: \((editor.value as? String) ?? "")")
    }

    func testReplaceAllChangesEveryMatch() {
        openRoot()
        app.typeKey("f", modifierFlags: [.command, .option])
        let field = findField
        XCTAssertTrue(field.waitForExistence(timeout: 5), "Find and Replace opens the find bar\n" + app.debugDescription)
        search(field, "apple")
        let replace = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Replace")).firstMatch
        XCTAssertTrue(replace.waitForExistence(timeout: 5), "The find bar shows Replace\n" + app.debugDescription)
        search(replace, "kiwi")
        let all = app.buttons["All"].firstMatch
        XCTAssertTrue(all.waitForExistence(timeout: 5), app.debugDescription)
        all.click()
        let replaced = NSPredicate(format: "value CONTAINS[c] %@ AND NOT (value CONTAINS[c] %@)", "kiwi pear kiwi", "apple")
        wait(for: [expectation(for: replaced, evaluatedWith: editor)], timeout: 5)
        // The change is the note's: leaving and coming back shows it.
        element("vault-row-Another.md").click()
        element("vault-row-Root.md").click()
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        wait(for: [expectation(for: replaced, evaluatedWith: editor)], timeout: 5)
    }

    func testUndoTakesBackReplaceAllInOneStep() {
        openRoot()
        app.typeKey("f", modifierFlags: [.command, .option])
        XCTAssertTrue(findField.waitForExistence(timeout: 5), app.debugDescription)
        search(findField, "apple")
        let replace = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Replace")).firstMatch
        XCTAssertTrue(replace.waitForExistence(timeout: 5), app.debugDescription)
        search(replace, "kiwi")
        app.buttons["All"].firstMatch.click()
        let replaced = NSPredicate(format: "value CONTAINS[c] %@", "kiwi pear kiwi")
        wait(for: [expectation(for: replaced, evaluatedWith: editor)], timeout: 5)
        editor.click()
        editor.typeKey("z", modifierFlags: .command)
        let restored = NSPredicate(format: "value CONTAINS[c] %@", "apple pear apple")
        wait(for: [expectation(for: restored, evaluatedWith: editor)], timeout: 5)
    }

    func testFindIsOffWhenNoNoteIsShowing() {
        XCTAssertTrue(element("vault-row-Root.md").waitForExistence(timeout: 15), app.debugDescription)
        app.typeKey("k", modifierFlags: .command)
        let command = app.textFields["command-search"]
        XCTAssertTrue(command.waitForExistence(timeout: 5), app.debugDescription)
        command.typeText("handwritten")
        command.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(element("ink-surface").waitForExistence(timeout: 5), app.debugDescription)
        app.menuBars.menuBarItems["Edit"].click()
        let find = app.menuBars.menuBarItems["Edit"].menuItems["Find"]
        XCTAssertTrue(find.waitForExistence(timeout: 5), app.debugDescription)
        find.hover()
        let findItem = find.menuItems["Find…"]
        XCTAssertTrue(findItem.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(findItem.isEnabled, "Find is off on a handwritten page")
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
    }

    func testUseSelectionForFindNeedsASelection() {
        openRoot()
        func useSelectionEnabled() -> Bool {
            let edit = app.menuBars.menuBarItems["Edit"]
            edit.click()
            let find = edit.menuItems["Find"]
            XCTAssertTrue(find.waitForExistence(timeout: 5), app.debugDescription)
            find.hover()
            let item = find.menuItems["Use Selection for Find"]
            XCTAssertTrue(item.waitForExistence(timeout: 5), app.debugDescription)
            let enabled = item.isEnabled
            app.typeKey(.escape, modifierFlags: [])
            app.typeKey(.escape, modifierFlags: [])
            return enabled
        }
        XCTAssertFalse(useSelectionEnabled(), "Nothing selected, nothing to search for")
        editor.click()
        editor.typeKey(.leftArrow, modifierFlags: [.option, .shift])
        XCTAssertTrue(useSelectionEnabled(), "A selected word can become the search")
    }
}
#endif
