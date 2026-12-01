import XCTest

/// The failed-save recovery banner, driven through its real buttons. The app (Debug, JET_UI_TEST_VAULT) is
/// launched with JET_UI_TEST_RECOVERY, which leaves a record of unsaved text for Root.md. Files are checked
/// on the Mac only: on iPad the vault lives in the app's container.
final class RecoveryTests: XCTestCase {
    private var app: XCUIApplication!
    private let vault = UUID()
    private let recovered = "# Recovered by test\n"

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["JET_UI_TEST_VAULT"] = vault.uuidString
        #if os(macOS)
        app.launchEnvironment["JET_UI_TEST_DIR"] = FileManager.default.temporaryDirectory.path
        #endif
        app.launchEnvironment["JET_UI_TEST_RECOVERY"] = recovered
        #if os(iOS)
        XCUIDevice.shared.orientation = .portrait
        #endif
        app.launch()
        #if os(iOS)
        let sidebar = app.buttons["Show Sidebar"]
        if sidebar.waitForExistence(timeout: 10) { sidebar.tap() }
        #endif
        let row = element("vault-row-Root.md")
        XCTAssertTrue(row.waitForExistence(timeout: 15), app.debugDescription)
        #if os(macOS)
        row.click()
        #else
        row.tap()
        #endif
        XCTAssertTrue(element("recovery-restore").waitForExistence(timeout: 10), app.debugDescription)
    }

    override func tearDownWithError() throws {
        if let testRun, !testRun.hasSucceeded {
            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.lifetime = .keepAlways
            add(hierarchy)
        }
        app.terminate()
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func press(_ identifier: String) {
        #if os(macOS)
        element(identifier).click()
        #else
        element(identifier).tap()
        #endif
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element(identifier))
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 10), .completed, app.debugDescription)
    }

    #if os(macOS)
    private var note: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("JetUITest-\(vault.uuidString)/Root.md")
    }
    private var record: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("JetUITestRecovery-\(vault.uuidString)/\(vault.uuidString)/\(vault.uuidString).jetrecovery")
    }
    #endif

    func testRestoreButtonRecoversTheText() throws {
        #if os(macOS)
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.path), "Record exists before Restore")
        #endif
        press("recovery-restore")
        let editor = element("markdown-editor")
        XCTAssertTrue(editor.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(editor.value as? String, recovered, "The editor shows the recovered text")
        #if os(macOS)
        let saved = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in (try? String(contentsOf: self.note, encoding: .utf8)) == self.recovered }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed, "The note file holds the recovered text")
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path), "The record is removed")
        #endif
    }

    func testDiscardButtonKeepsTheNoteAndDropsTheRecord() throws {
        #if os(macOS)
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.path), "Record exists before Discard")
        #endif
        press("recovery-discard")
        let editor = element("markdown-editor")
        XCTAssertTrue(editor.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(editor.value as? String, "# Root\n", "The editor still shows the saved note")
        #if os(macOS)
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "# Root\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path), "The record is removed")
        #endif
    }
}
