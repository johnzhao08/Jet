import XCTest

/// Deletes the vault (and recovery folder) one UI test run created.
///
/// With `dir` (Mac), the test passed the app a folder in the runner's own container, so the runner deletes
/// them itself: another running Jet on the same vault can take events meant for the next test.
///
/// Without it, they are in the app's container (iPad) or temporary folder (Mac), which the sandboxed
/// runner cannot write. So the app is relaunched with the same JET_UI_TEST_VAULT id and
/// JET_UI_TEST_CLEANUP: it removes only folders named for that id, opens nothing, and reports the result
/// in an element with identifier `ui-test-cleanup`.
func removeUITestVault(_ vault: UUID, dir: String? = nil) {
    if let dir {
        for suffix in ["", "-Recovery"] {
            let folder = URL(fileURLWithPath: dir).appendingPathComponent("JetUITest-\(vault.uuidString)\(suffix)")
            do { try FileManager.default.removeItem(at: folder) } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            } catch { XCTFail("UI test cleanup failed: \(folder.lastPathComponent): \(error.localizedDescription)") }
        }
        return
    }
    let app = XCUIApplication()
    app.launchEnvironment["JET_UI_TEST_VAULT"] = vault.uuidString
    app.launchEnvironment["JET_UI_TEST_CLEANUP"] = "1"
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
