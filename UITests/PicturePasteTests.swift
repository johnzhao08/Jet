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

    /// Presses Command-V. In the simulator the first key pressed with the page (not a text field) focused is
    /// often lost while its hardware keyboard connects (Command-Z too), so one that does nothing goes first.
    private func pressPaste() {
        app.typeKey(.escape, modifierFlags: [])
        Thread.sleep(forTimeInterval: 2)
        app.typeKey("v", modifierFlags: .command)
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
        pressPaste()
        XCTAssertTrue(deletePicture.waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Undo"].firstMatch.tap()
        XCTAssertTrue(deletePicture.waitForNonExistence(timeout: 5), "Undo takes the picture off")
    }

    /// Zoomed in and scrolled to the page's far edge, a picture still lands on screen.
    func testPastesInViewWhenZoomedIn() {
        openNewHandwrittenNote()
        let canvas = app.scrollViews["ink-page-canvas"].firstMatch
        canvas.pinch(withScale: 3, velocity: 3)
        let hand = app.buttons["Hand"].firstMatch
        hand.tap()
        for _ in 0..<3 {
            canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
                .press(forDuration: 0.05, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)))
        }
        hand.tap()
        copyPicture()
        pressPaste()
        XCTAssertTrue(deletePicture.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(deletePicture.isHittable, "The selected picture is on screen")
    }
}
#endif
