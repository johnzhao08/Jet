#if os(iOS)
import XCTest
import UIKit

/// Pasting a copied picture onto a handwritten note on iPad, from the toolbar and with Command-V.
final class PicturePasteTests: XCTestCase {
    private var app: XCUIApplication!
    private let vault = UUID()

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["JET_UI_TEST_VAULT"] = vault.uuidString
        XCUIDevice.shared.orientation = .portrait
        app.launch()
    }

    override func tearDownWithError() throws {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.terminate()
        removeUITestVault(vault)
    }

    private func copyPicture() {
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 200)).image { context in
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        }
    }

    private func openNewHandwrittenNote() {
        let create = app.buttons["New handwritten note"]
        XCTAssertTrue(create.waitForExistence(timeout: 15), app.debugDescription)
        create.tap()
        let confirm = app.alerts.buttons["Create"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), app.debugDescription)
        confirm.tap()
        XCTAssertTrue(app.scrollViews["ink-page-canvas"].firstMatch.waitForExistence(timeout: 10), app.debugDescription)
    }

    /// The pasted picture arrives selected, with its Delete button showing.
    private var deletePicture: XCUIElement { app.buttons["Delete"].firstMatch }

    func testPastesFromTheToolbar() {
        openNewHandwrittenNote()
        copyPicture()
        app.buttons["Insert picture"].firstMatch.tap()
        let paste = app.buttons["Paste"].firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5), app.debugDescription)
        paste.tap()
        XCTAssertTrue(deletePicture.waitForExistence(timeout: 10), app.debugDescription)
    }

    func testPastesWithCommandV() {
        openNewHandwrittenNote()
        copyPicture()
        app.typeKey("v", modifierFlags: .command)
        XCTAssertTrue(deletePicture.waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Undo"].firstMatch.tap()
        XCTAssertTrue(deletePicture.waitForNonExistence(timeout: 5), "Undo takes the picture off")
    }
}
#endif
