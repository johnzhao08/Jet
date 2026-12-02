import XCTest
@testable import JetKit

final class SyncNoticeTests: XCTestCase {
    func testNoticeWordingIsPlainAndCountsCopies() {
        var report = SyncReport()
        XCTAssertNil(report.notice)
        report.keptBoth = ["A.md"]
        XCTAssertEqual(report.notice, "1 note was edited on two devices. Both versions were kept.")
        report.keptBoth = ["A.md", "B.md"]
        XCTAssertEqual(report.notice, "2 notes were edited on two devices. Both versions were kept.")
        report.keptBoth.formUnion(["A.md"])
        XCTAssertEqual(report.keptBoth.count, 2, "the same note counts once")
    }

    func testNoticesUseNoTechnicalTerms() {
        XCTAssertEqual(SyncInterrupted.notice,
                       "Sync couldn't finish combining changes. Your notes are safe and sync will finish next time.")
        var report = SyncReport()
        report.keptBoth = ["A.md"]
        let texts = [SyncInterrupted.notice, SyncPaused(reason: "An earlier update didn't finish.").localizedDescription,
                     report.notice ?? ""]
        for text in texts {
            for term in ["git", "merge", "commit", "conflict", "branch", "checkout"] {
                XCTAssertFalse(text.lowercased().contains(term), "\(term) in \(text)")
            }
        }
    }
}
