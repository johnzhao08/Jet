import SwiftUI
import XCTest
@testable import JetKit

#if os(macOS)
import AppKit

final class MarkdownEditorIMETests: XCTestCase {
    @MainActor
    func testMarkedTextSurvivesRefreshAndCommitReachesBinding() {
        let (view, editor, coordinator) = makeEditor()
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: implicitRange)

        coordinator.update(editor)
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertEqual(view.string, "# ni")
        XCTAssertEqual(editor.text, "# ")

        view.insertText("你", replacementRange: implicitRange)
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(editor.text, "# 你")
        let font = view.textStorage?.attribute(.font, at: 2, effectiveRange: nil) as? NSFont
        XCTAssertEqual(font, MarkdownTheme.headingFont(1))
    }

    @MainActor
    func testUnmarkWithoutTextChangeCommitsToBinding() async {
        let (view, editor, coordinator) = makeEditor()
        view.coordinator = coordinator
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: implicitRange)
        coordinator.update(editor)
        XCTAssertEqual(editor.text, "# ")

        view.unmarkText()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(editor.text, "# ni")
        // Composition ended, so a later external reload applies again.
        editor.text = "# ni more"
        coordinator.update(editor)
        XCTAssertEqual(view.string, "# ni more")
    }

    @MainActor
    func testExternalUpdateKeepsBothEditsWhenSeparate() {
        var conflicts = 0
        let (view, editor, coordinator) = makeEditor(text: "# \n\ntail", onConflict: { conflicts += 1 })
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: implicitRange)
        editor.text = "# \n\ntail more"
        coordinator.update(editor)

        XCTAssertTrue(view.hasMarkedText())
        XCTAssertEqual(view.string, "# ni\n\ntail")
        XCTAssertEqual(editor.text, "# \n\ntail more")

        view.insertText("你", replacementRange: implicitRange)
        XCTAssertEqual(view.string, "# 你\n\ntail more")
        XCTAssertEqual(editor.text, "# 你\n\ntail more")
        XCTAssertEqual(view.selectedRange(), NSRange(location: 3, length: 0))
        XCTAssertEqual(conflicts, 0)
    }

    @MainActor
    func testOverlappingExternalUpdateKeepsBothSides() {
        var conflicts = 0
        let (view, editor, coordinator) = makeEditor(text: "# \n\ntail", onConflict: { conflicts += 1 })
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: implicitRange)
        editor.text = "# X\n\ntail"
        coordinator.update(editor)

        view.insertText("你", replacementRange: implicitRange)
        XCTAssertEqual(view.string, editor.text)
        XCTAssertTrue(editor.text.hasPrefix("# X\n\ntail"))
        XCTAssertTrue(editor.text.contains("你"))
        XCTAssertEqual(conflicts, 1)
    }

    @MainActor
    func testExternalReloadKeepsNoticeUntilUserEdits() {
        var notice = CompositionConflictNotice()
        notice.conflicted()
        let (view, editor, coordinator) = makeEditor(onUserEdit: { notice.userEdited() })

        editor.text = "# reloaded"
        coordinator.update(editor)
        XCTAssertEqual(view.string, "# reloaded")
        XCTAssertTrue(notice.isShown)

        view.insertText("a", replacementRange: NSRange(location: view.string.utf16.count, length: 0))
        XCTAssertEqual(editor.text, "# reloadeda")
        XCTAssertFalse(notice.isShown)
    }

    @MainActor
    func testAcceptedNonConflictingMergeWithUserTextClearsNotice() {
        var notice = CompositionConflictNotice()
        notice.conflicted()
        var conflicts = 0
        let (view, editor, coordinator) = makeEditor(text: "# \n\ntail", onConflict: { conflicts += 1 },
                                                     onUserEdit: { notice.userEdited() })
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: implicitRange)
        editor.text = "# \n\ntail more"
        coordinator.update(editor)
        XCTAssertTrue(notice.isShown)

        view.insertText("你", replacementRange: implicitRange)
        XCTAssertEqual(editor.text, "# 你\n\ntail more")
        XCTAssertEqual(conflicts, 0)
        XCTAssertFalse(notice.isShown)
    }

    private let implicitRange = NSRange(location: NSNotFound, length: 0)

    @MainActor
    private func makeEditor(text initial: String = "# ", onConflict: @escaping () -> Void = {},
                            onUserEdit: @escaping () -> Void = {}) -> (MarkdownNSTextView, MarkdownTextView, MarkdownTextView.Coordinator) {
        _ = NSApplication.shared
        var text = initial
        let editor = MarkdownTextView(text: Binding(get: { text }, set: { text = $0 }), insertion: .constant(nil),
                                  onCompositionConflict: onConflict, onUserEdit: onUserEdit) { _ in [] }
        let coordinator = editor.makeCoordinator()
        let view = MarkdownNSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        view.string = text
        view.setSelectedRange(NSRange(location: 2, length: 0))
        view.delegate = coordinator
        coordinator.textView = view
        return (view, editor, coordinator)
    }
}
#elseif os(iOS)
import UIKit

final class MarkdownEditorIMETests: XCTestCase {
    @MainActor
    func testMarkedTextSurvivesRefreshAndCommitReachesBinding() {
        let (view, editor, coordinator) = makeEditor()
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        coordinator.update(editor, view: view)

        XCTAssertNotNil(view.markedTextRange)
        XCTAssertEqual(view.text, "# ni")
        XCTAssertEqual(editor.text, "# ")

        view.insertText("你")
        XCTAssertNil(view.markedTextRange)
        XCTAssertEqual(editor.text, "# 你")
        let font = view.textStorage.attribute(.font, at: 2, effectiveRange: nil) as? UIFont
        XCTAssertEqual(font, UIFont.boldSystemFont(ofSize: 15 * CGFloat(1.85 - 0.14)))
    }

    @MainActor
    func testExternalUpdateKeepsBothEditsWhenSeparate() async {
        let (view, editor, coordinator) = makeEditor(text: "# \n\ntail")
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        editor.text = "# \n\ntail more"
        coordinator.update(editor, view: view)

        XCTAssertNotNil(view.markedTextRange)
        XCTAssertEqual(view.text, "# ni\n\ntail")
        XCTAssertEqual(editor.text, "# \n\ntail more")

        view.unmarkText()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(view.text, "# ni\n\ntail more")
        XCTAssertEqual(editor.text, "# ni\n\ntail more")
    }

    @MainActor
    func testOverlappingExternalUpdateKeepsBothSides() async {
        var conflicts = 0
        let (view, editor, coordinator) = makeEditor(text: "# \n\ntail", onConflict: { conflicts += 1 })
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        editor.text = "# X\n\ntail"
        coordinator.update(editor, view: view)

        view.unmarkText()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(view.text, editor.text)
        XCTAssertTrue(editor.text.hasPrefix("# X\n\ntail"))
        XCTAssertTrue(editor.text.contains("ni"))
        XCTAssertEqual(conflicts, 1)
    }

    @MainActor
    private func makeEditor(text initial: String = "# ", onConflict: @escaping () -> Void = {}) -> (MarkdownUITextView, MarkdownPadEditor, MarkdownPadEditor.Coordinator) {
        var text = initial
        let editor = MarkdownPadEditor(text: Binding(get: { text }, set: { text = $0 }), insertion: .constant(nil),
                                       action: nil, fontSize: 15, completion: { _ in }, onCompositionConflict: onConflict)
        let coordinator = editor.makeCoordinator()
        let view = MarkdownUITextView()
        view.text = text
        view.selectedRange = NSRange(location: 2, length: 0)
        view.delegate = coordinator
        return (view, editor, coordinator)
    }
}
#endif

final class CompositionMergeTests: XCTestCase {
    func testSeparateEditsAreBothKept() {
        let r = CompositionMerge.merge(base: "# \n\ntail", local: "# 你\n\ntail", external: "# \n\ntail more")
        XCTAssertEqual(r.text, "# 你\n\ntail more")
        XCTAssertEqual(r.cursor, 3)
        XCTAssertFalse(r.conflicted)
    }

    func testExternalChangeBeforeUserEditShiftsIt() {
        let r = CompositionMerge.merge(base: "a\n\nb", local: "a\n\nb你", external: "Hello a\n\nb")
        XCTAssertEqual(r.text, "Hello a\n\nb你")
        XCTAssertFalse(r.conflicted)
    }

    func testOverlapKeepsExternalAndAppendsUserText() {
        let r = CompositionMerge.merge(base: "# \n\ntail", local: "# 你\n\ntail", external: "# X\n\ntail")
        XCTAssertEqual(r.text, "# X\n\ntail\n你")
        XCTAssertTrue(r.conflicted)
    }

    func testUnchangedExternalReturnsLocalAndNoEditReturnsExternal() {
        XCTAssertEqual(CompositionMerge.merge(base: "a", local: "ab", external: "a").text, "ab")
        XCTAssertEqual(CompositionMerge.merge(base: "a", local: "a", external: "new").text, "new")
    }

    func testSurrogatePairsStayIntact() {
        let r = CompositionMerge.merge(base: "😀\n\nx", local: "😀\n\nx你", external: "😁\n\nx")
        XCTAssertEqual(r.text, "😁\n\nx你")
    }

    func testCombiningAccentStaysAttachedOnConflict() {
        let r = CompositionMerge.merge(base: "e", local: "e\u{0301}", external: "x")
        XCTAssertEqual(r.text, "x\ne\u{0301}")
        XCTAssertTrue(r.conflicted)
    }

    func testGraphemeClustersAreNeverSplit() {
        for cluster in ["👨‍👩‍👧", "🇨🇦", "\u{1112}\u{1161}\u{11AB}", "你", "👍🏽"] {
            let r = CompositionMerge.merge(base: "a", local: "a" + cluster, external: "b")
            XCTAssertEqual(r.text, "b\n" + cluster)
            XCTAssertTrue(r.conflicted)
        }
        // Jamo composing in place: the syllable replaces the lone jamo whole.
        let h = CompositionMerge.merge(base: "x\n\n\u{1112}", local: "x\n\n\u{1112}\u{1161}", external: "y\n\n\u{1112}")
        XCTAssertEqual(h.text, "y\n\n\u{1112}\u{1161}")
        XCTAssertFalse(h.conflicted)
    }

    func testAccentAfterSeparatedEditMergesInPlace() {
        let r = CompositionMerge.merge(base: "e\n\nz", local: "e\u{0301}\n\nz", external: "e\n\nz more")
        XCTAssertEqual(r.text, "e\u{0301}\n\nz more")
        XCTAssertFalse(r.conflicted)
    }
}

final class CompositionConflictNoticeTests: XCTestCase {
    func testDeletionOnlyOverlapDoesNotRaiseNotice() {
        let merged = CompositionMerge.merge(base: "abc", local: "ac", external: "aBc")
        XCTAssertTrue(merged.conflicted)
        XCTAssertEqual(merged.text, "aBc")
        XCTAssertFalse(CompositionConflictNotice.shouldRaise(merged, external: "aBc"))
    }

    func testAppendingConflictRaisesNotice() {
        let merged = CompositionMerge.merge(base: "# \n\ntail", local: "# 你\n\ntail", external: "# X\n\ntail")
        XCTAssertTrue(CompositionConflictNotice.shouldRaise(merged, external: "# X\n\ntail"))
        var notice = CompositionConflictNotice()
        notice.conflicted()
        XCTAssertTrue(notice.isShown)
    }

    func testMessageDoesNotClaimAnotherDevice() {
        XCTAssertFalse(CompositionConflictNotice.message.contains("device"))
    }

    @MainActor
    func testReadingToggleAndPictureAppendReportUserEdit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("n.md")
        try "- [ ] a\n".write(to: url, atomically: true, encoding: .utf8)
        let model = MarkdownNoteModel(url: url)
        var notice = CompositionConflictNotice()

        notice.conflicted()
        model.toggleTask(atLine: 0) { notice.userEdited() }
        XCTAssertTrue(model.text.hasPrefix("- [x] a"))
        XCTAssertFalse(notice.isShown)

        notice.conflicted()
        model.appendEmbed("![[p.png]]") { notice.userEdited() }
        XCTAssertTrue(model.text.contains("![[p.png]]"))
        XCTAssertFalse(notice.isShown)

        notice.conflicted()
        model.toggleTask(atLine: 99) { notice.userEdited() }
        XCTAssertTrue(notice.isShown)
    }

    func testUserEditClearsNotice() {
        var notice = CompositionConflictNotice()
        notice.conflicted()
        notice.userEdited()
        XCTAssertFalse(notice.isShown)
    }

    func testDismissClearsNotice() {
        var notice = CompositionConflictNotice()
        notice.conflicted()
        notice.dismiss()
        XCTAssertFalse(notice.isShown)
    }
}
