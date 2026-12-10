#if os(macOS)
import AppKit
import CoreText
import XCTest

final class PDFFindTests: XCTestCase {
    private var app: XCUIApplication!
    private let vault = UUID()

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["JET_UI_TEST_VAULT"] = vault.uuidString
        app.launchArguments += ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
        app.launch()
    }

    override func tearDownWithError() throws {
        if let testRun, !testRun.hasSucceeded {
            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.lifetime = .keepAlways
            add(hierarchy)
        }
        app.terminate()
        removeUITestVault(vault)
    }

    func testFindNavigatesPDFMatches() throws {
        let root = app.descendants(matching: .any)["vault-row-Root.md"].firstMatch
        XCTAssertTrue(root.waitForExistence(timeout: 15), app.debugDescription)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Find-\(vault).pdf")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        var page = CGRect(x: 0, y: 0, width: 612, height: 792)
        let pdf = try XCTUnwrap(CGContext(file as CFURL, mediaBox: &page, nil))
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: "papaya", attributes: [.font: NSFont.systemFont(ofSize: 22)]
        ))
        for _ in 0..<2 {
            pdf.beginPDFPage(nil)
            pdf.textPosition = CGPoint(x: 72, y: 768)
            CTLineDraw(line, pdf)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        app.open(file)

        let window = app.windows[file.lastPathComponent].firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15), app.debugDescription)
        let surface = window.descendants(matching: .any)["ink-surface"].firstMatch
        XCTAssertTrue(surface.waitForExistence(timeout: 10), app.debugDescription)
        let field = window.searchFields["pdf-find-field"].firstMatch
        let count = window.staticTexts["pdf-find-count"].firstMatch
        func checkCount(_ label: String) {
            let predicate = NSPredicate(format: "label == %@ OR value == %@", label, label)
            wait(for: [expectation(for: predicate, evaluatedWith: count)], timeout: 5)
        }

        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        app.typeText("papaya")
        checkCount("1 of 2")
        let viewport = window.descendants(matching: .any)["pdf-scroll-area"].firstMatch
        XCTAssertTrue(viewport.exists, app.debugDescription)
        XCTAssertGreaterThanOrEqual(viewport.frame.minY, field.frame.maxY)
        let firstPageY = surface.frame.minY
        let matchY = firstPageY + 18 * surface.frame.width / page.width
        XCTAssertGreaterThanOrEqual(matchY, viewport.frame.minY)
        XCTAssertLessThan(matchY, viewport.frame.maxY)
        app.typeKey(.return, modifierFlags: [.shift])
        checkCount("2 of 2")
        let scrolled = NSPredicate { _, _ in surface.frame.minY < firstPageY - 40 }
        wait(for: [expectation(for: scrolled, evaluatedWith: nil)], timeout: 5)
        app.typeKey(.return, modifierFlags: [])
        checkCount("1 of 2")

        window.descendants(matching: .any)["ink-tool-hand"].firstMatch.click()
        viewport.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).click()
        let focused = NSPredicate(format: "value CONTAINS %@", ", keyboard focused")
        wait(for: [expectation(for: focused, evaluatedWith: surface)], timeout: 5)
        app.typeKey("g", modifierFlags: .command)
        checkCount("2 of 2")
        app.typeKey("f", modifierFlags: .command)
        app.typeText("mango")
        XCTAssertEqual(field.value as? String, "mango")
        checkCount("No results")
        app.typeKey(.escape, modifierFlags: [])
        wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: field)], timeout: 5)
        wait(for: [expectation(for: focused, evaluatedWith: surface)], timeout: 5)
    }
}
#endif
