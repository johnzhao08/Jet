#if os(iOS)
import XCTest

/// Pinch-zooming a PDF on iPad keeps the page under the middle of the view where it was.
/// Relies on the "ink-page-canvas" accessibility value "N strokes, scroll y Y, zoom Z" and the
/// Debug-only JET_UI_TEST_PDF_PAGES seed, which puts Pages.pdf in the test vault.
final class PDFZoomTests: XCTestCase {
    private var app: XCUIApplication!
    private let vault = UUID()

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchEnvironment["JET_UI_TEST_VAULT"] = vault.uuidString
        app.launchEnvironment["JET_UI_TEST_PDF_PAGES"] = "6"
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

    private var canvas: XCUIElement { app.scrollViews["ink-page-canvas"].firstMatch }

    private struct State { var y: CGFloat; var zoom: CGFloat }

    private var state: State? {
        let value = (canvas.value as? String) ?? ""
        guard let y = value.range(of: #"scroll y (-?\d+)"#, options: .regularExpression),
              let z = value.range(of: #"zoom (\d+\.\d+)"#, options: .regularExpression),
              let yy = Double(value[y].dropFirst("scroll y ".count)),
              let zz = Double(value[z].dropFirst("zoom ".count)) else { return nil }
        return State(y: CGFloat(yy), zoom: CGFloat(zz))
    }

    /// The page point (in page points) at the vertical middle of the view.
    private func centerPageY() throws -> CGFloat {
        let s = try XCTUnwrap(state, "canvas value: \((canvas.value as? String) ?? "nil")")
        return (s.y + canvas.frame.height / 2) / s.zoom
    }

    private func settle() { Thread.sleep(forTimeInterval: 1.0) }

    func testPinchKeepsThePlaceOnThePage() throws {
        let row = app.descendants(matching: .any)["vault-row-Pages.pdf"].firstMatch
        if !row.waitForExistence(timeout: 5) {
            let sidebar = app.buttons["Show Sidebar"].firstMatch
            XCTAssertTrue(sidebar.waitForExistence(timeout: 10), app.debugDescription)
            sidebar.tap()
        }
        XCTAssertTrue(row.waitForExistence(timeout: 15), app.debugDescription)
        row.tap()
        XCTAssertTrue(canvas.waitForExistence(timeout: 10), app.debugDescription)
        settle()

        // Scroll to roughly the middle of page 3.
        for _ in 0..<12 {
            canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
                .press(forDuration: 0.05, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
            if (try? centerPageY()).map({ $0 > 2.5 * 1100 }) == true { break }
        }
        settle()
        let start = try centerPageY()
        add(XCTAttachment(string: "start value: \((canvas.value as? String) ?? "") centerPageY \(start)"))
        XCTAssertGreaterThan(start, 1900, "scrolled well into the document: \((canvas.value as? String) ?? "")")

        var log: [String] = []
        for (name, scale, velocity) in [("in", 2.0, 2.0), ("out", 0.5, -2.0), ("in again", 1.8, 2.0),
                                        ("below fit", 0.3, -2.0), ("out of range", 0.2, -3.0)] as [(String, CGFloat, CGFloat)] {
            canvas.pinch(withScale: scale, velocity: velocity)
            settle()
            let now = try centerPageY()
            log.append("\(name): \((canvas.value as? String) ?? "") centerPageY \(Int(now)) (start \(Int(start)))")
            // 600 page points is most of a page: the page changed, not just a little drift.
            XCTAssertEqual(now, start, accuracy: 150, "pinch \(name) moved the page\n" + log.joined(separator: "\n"))
        }
        print("PDFZOOM LOG\n" + log.joined(separator: "\n"))
    }
}
#endif
