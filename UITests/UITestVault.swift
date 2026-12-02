import XCTest

/// Deletes the vault (and recovery folder) one UI test run created, by relaunching the app with the same
/// JET_UI_TEST_VAULT id and JET_UI_TEST_CLEANUP. The app removes only folders named for that id, in its
/// own container (or `dir` on the Mac), and opens nothing; it reports the result in an element with identifier `ui-test-cleanup`. On iPad this is the only way to reach them.
func removeUITestVault(_ vault: UUID, dir: String? = nil) {
    let app = XCUIApplication()
    app.launchEnvironment["JET_UI_TEST_VAULT"] = vault.uuidString
    app.launchEnvironment["JET_UI_TEST_CLEANUP"] = "1"
    if let dir { app.launchEnvironment["JET_UI_TEST_DIR"] = dir }
    app.launch()
    // The cleanup launch shows "ok" or "failed: <message>" once both folders are gone.
    let status = app.staticTexts["ui-test-cleanup"]
    if status.waitForExistence(timeout: 20) {
        let text = status.label.isEmpty ? (status.value as? String ?? "") : status.label
        if text != "ok" { XCTFail("UI test cleanup \(text)") }
    } else {
        XCTFail("UI test cleanup reported nothing")
    }
    app.terminate()
}
