#if os(iOS)
import XCTest
import CoreGraphics

/// Pinch-zooming a PDF on iPad keeps the page under the middle of the view where it was, and keeps the ink
/// on the page. Relies on:
///  - the "ink-page-canvas" accessibility value "N strokes, scroll y Y, zoom Z";
///  - the Debug-only JET_UI_TEST_PDF_PAGES seed: Pages.pdf whose pages each have a red rectangle, and a
///    sidecar with a blue cross of ink centred on each rectangle.
/// The alignment check reads a screenshot's pixels: the centre of the visible blue ink must stay on the
/// centre of the visible red rectangle (a drift means the ink and the page layers fell out of step).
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
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.lifetime = .keepAlways
            add(shot)
        }
        app.terminate()
        removeUITestVault(vault)
    }

    private var canvas: XCUIElement { app.scrollViews["ink-page-canvas"].firstMatch }
    private var canvasValue: String { (canvas.value as? String) ?? "" }

    private struct State { var y: CGFloat; var zoom: CGFloat }

    private var state: State? {
        let value = canvasValue
        guard let y = value.range(of: #"scroll y (-?\d+)"#, options: .regularExpression),
              let z = value.range(of: #"zoom (\d+\.\d+)"#, options: .regularExpression),
              let yy = Double(value[y].dropFirst("scroll y ".count)),
              let zz = Double(value[z].dropFirst("zoom ".count)) else { return nil }
        return State(y: CGFloat(yy), zoom: CGFloat(zz))
    }

    private var zoom: CGFloat { state?.zoom ?? 0 }

    /// The page point (in page points) at the vertical middle of the view.
    private var centerPageY: CGFloat? {
        state.map { ($0.y + canvas.frame.height / 2) / $0.zoom }
    }

    /// Waits until `condition` holds, polling the app's accessibility state.
    private func wait(_ message: String, timeout: TimeInterval = 10, until condition: @escaping () -> Bool) {
        let done = expectation(for: NSPredicate { _, _ in condition() }, evaluatedWith: nil)
        XCTWaiter().wait(for: [done], timeout: timeout)
        XCTAssertTrue(condition(), message + "\nvalue: \(canvasValue)")
    }

    /// Waits for the canvas's reported scroll and zoom to stop changing (a pinch settles and bounces back).
    private func waitUntilStable() {
        var last = canvasValue
        var since = Date()
        wait("The page stops moving", timeout: 15) {
            let now = self.canvasValue
            if now != last { last = now; since = Date() }
            return !now.isEmpty && Date().timeIntervalSince(since) > 0.7
        }
    }

    // MARK: Pixels

    private struct Alignment { var dx: CGFloat; var dy: CGFloat }

    /// How far the centre of the blue ink is from the centre of the red landmark, as a fraction of the
    /// landmark's size; nil when either is not (fully) on screen.
    private func inkOffsetFromLandmark() -> Alignment? {
        guard let image = canvas.screenshot().image.cgImage else { return nil }
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var red = (minX: width, maxX: -1, minY: height, maxY: -1)
        var blue = red
        // Only the landmark this test centred on: the other pages' landmarks are 1,349 page points away, so look
        // at a band of 600 page points either side of the view's middle, which the pinches keep near it.
        let pixelsPerPagePoint = CGFloat(height) / canvas.frame.height * zoom
        let band = Int(600 * pixelsPerPagePoint)
        for y in stride(from: max(0, height / 2 - band), to: min(height, height / 2 + band), by: 2) {
            for x in stride(from: 0, to: width, by: 2) {
                let i = (y * width + x) * 4
                let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
                if r > 180, g < 70, b < 70 {
                    red = (min(red.minX, x), max(red.maxX, x), min(red.minY, y), max(red.maxY, y))
                } else if b > 180, r < 90, g < 90 {
                    blue = (min(blue.minX, x), max(blue.maxX, x), min(blue.minY, y), max(blue.maxY, y))
                }
            }
        }
        guard red.maxX > red.minX, blue.maxX > blue.minX else { return nil }
        // A landmark touching the screenshot's edge is cut off, so its centre means nothing.
        guard red.minX > 4, red.minY > 4, red.maxX < width - 6, red.maxY < height - 6 else { return nil }
        let size = CGSize(width: red.maxX - red.minX, height: red.maxY - red.minY)
        return Alignment(dx: CGFloat((blue.minX + blue.maxX) - (red.minX + red.maxX)) / 2 / size.width,
                         dy: CGFloat((blue.minY + blue.maxY) - (red.minY + red.maxY)) / 2 / size.height)
    }

    private func assertInkAligned(_ step: String) throws {
        // The pages draw in tiles after a scroll or zoom, so give the landmark a moment to appear.
        var measured: Alignment?
        let drawn = expectation(for: NSPredicate { _, _ in measured = self.inkOffsetFromLandmark(); return measured != nil },
                                evaluatedWith: nil)
        XCTWaiter().wait(for: [drawn], timeout: 8)
        let alignment = try XCTUnwrap(measured,
                                      "\(step): the landmark and the ink are on screen to measure\n\(canvasValue)")
        XCTAssertEqual(alignment.dx, 0, accuracy: 0.1, "\(step): ink drifted sideways off the landmark\n\(canvasValue)")
        XCTAssertEqual(alignment.dy, 0, accuracy: 0.1, "\(step): ink drifted vertically off the landmark\n\(canvasValue)")
    }

    // MARK: Page geometry (the Debug seed's PDF, laid out the way `PDFPages` does)

    /// Page points: the handwriting page width, the gap above and between pages, and a 612 x 792 PDF page
    /// scaled to that width. The seeded landmark's centre is 360 PDF points up from the page's bottom.
    private let pageWidth: CGFloat = 1024, gap: CGFloat = 24
    private func landmarkCenterY(page index: Int) -> CGFloat {
        let k = pageWidth / 612
        return gap + CGFloat(index) * (792 * k + gap) + (792 - 360) * k
    }

    // MARK: Test

    func testPinchKeepsThePlaceAndTheInkOnThePage() throws {
        let row = app.descendants(matching: .any)["vault-row-Pages.pdf"].firstMatch
        if !row.waitForExistence(timeout: 5) {
            let sidebar = app.buttons["Show Sidebar"].firstMatch
            XCTAssertTrue(sidebar.waitForExistence(timeout: 10), app.debugDescription)
            sidebar.tap()
        }
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        row.tap()
        XCTAssertTrue(canvas.waitForExistence(timeout: 10), app.debugDescription)
        waitUntilStable()
        let fit = zoom
        XCTAssertGreaterThan(fit, 0.5, "Opens at the page's width: \(canvasValue)")
        XCTAssertTrue(canvasValue.hasPrefix("12 strokes"), "The seeded ink loaded: \(canvasValue)")

        // The Hand tool, so the setup drags scroll instead of drawing.
        let hand = app.descendants(matching: .any)["ink-tool-hand"].firstMatch
        XCTAssertTrue(hand.waitForExistence(timeout: 10), app.debugDescription)
        hand.tap()

        // Scroll to the landmark on page 3.
        let landmarkY = landmarkCenterY(page: 2)
        // Drag by about the distance still to go. The page only starts to follow the finger after the first
        // ~160 points of a slow drag (measured on the simulator), so that much is added; any overshoot is
        // corrected by the next drag, back the other way.
        for _ in 0..<40 {
            guard let y = centerPageY, let now = state else { break }
            if abs(y - landmarkY) < 60 { break }
            let height = canvas.frame.height
            let needed = (landmarkY - y) * now.zoom
            let distance = max(-0.7, min(0.7, (needed + (needed < 0 ? -160 : 160)) / height))   // fraction of the view, + = forward
            let from = 0.5 + distance / 2, to = 0.5 - distance / 2
            canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
                .press(forDuration: 0.05, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
            waitUntilStable()
        }
        let start = try XCTUnwrap(centerPageY, canvasValue)
        XCTAssertEqual(start, landmarkY, accuracy: 100, "Scrolled to page 3's landmark: \(canvasValue)")
        try assertInkAligned("before zooming")

        func pinch(_ name: String, scale: CGFloat, velocity: CGFloat, check: (CGFloat, CGFloat) -> Void) throws {
            let before = zoom
            canvas.pinch(withScale: scale, velocity: velocity)
            waitUntilStable()
            check(before, zoom)
            let now = try XCTUnwrap(centerPageY, canvasValue)
            // 100 page points is a tenth of a page: the same place, not just the same page.
            XCTAssertEqual(now, start, accuracy: 100, "pinch \(name) moved the page (\(Int(now)) vs \(Int(start)))\n\(canvasValue)")
            try assertInkAligned("after pinch \(name)")
        }

        try pinch("in", scale: 3, velocity: 0.5) { before, after in
            XCTAssertGreaterThan(after, before * 1.2, "Zoom grew: \(before) to \(after)")
        }
        try pinch("out", scale: 0.5, velocity: -0.5) { before, after in
            XCTAssertLessThan(after, before * 0.9, "Zoom shrank: \(before) to \(after)")
        }
        try pinch("in again", scale: 3, velocity: 0.5) { before, after in
            XCTAssertGreaterThan(after, before * 1.2, "Zoom grew: \(before) to \(after)")
        }
        try pinch("below fit", scale: 0.3, velocity: -0.5) { _, after in
            XCTAssertEqual(after, fit, accuracy: 0.02, "Pinching below fit bounces back to fit")
        }
        try pinch("below fit again", scale: 0.4, velocity: -0.5) { _, after in
            XCTAssertEqual(after, fit, accuracy: 0.02, "Stays at fit")
        }
    }
}
#endif
