#if os(iOS)
import SwiftUI
import UIKit

struct MarkdownPadEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var insertion: String?
    let action: MarkdownEditorAction?
    let fontSize: CGFloat
    let completion: (MarkdownCompletion?) -> Void
    /// Called when composed text overlapped a reload and was kept at the end of the note.
    var onCompositionConflict: () -> Void = {}
    /// Called when the user edits the note themselves.
    var onUserEdit: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = MarkdownUITextView()
        view.accessibilityIdentifier = "markdown-editor"
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 20, left: 16, bottom: 20, right: 16)
        view.smartQuotesType = .no
        view.smartDashesType = .no
        // Command-F (or Find in the edit menu) finds in the note, with Replace.
        view.isFindInteractionEnabled = true
        view.delegate = context.coordinator
        view.text = text
        context.coordinator.style(view)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.update(self, view: view)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: MarkdownPadEditor
        private var lastAction: UUID?
        private var synchronizedText: String
        private var composing = false
        /// The text as it was when composition began.
        private var compositionBase: String?

        init(_ parent: MarkdownPadEditor) {
            self.parent = parent
            synchronizedText = parent.text
        }

        func update(_ parent: MarkdownPadEditor, view: UITextView) {
            let resized = self.parent.fontSize != parent.fontSize
            self.parent = parent
            if view.markedTextRange != nil { beginComposition() }
            guard !composing else { return }
            if applyExternalText(to: view) || resized { style(view) }
            scheduleActions(in: view)
        }

        private func beginComposition() {
            if !composing { compositionBase = synchronizedText }
            composing = true
        }

        @discardableResult
        private func applyExternalText(to view: UITextView) -> Bool {
            let text = parent.text
            synchronizedText = text
            guard view.text != text else { return false }
            let selection = view.selectedRange
            let length = text.utf16.count
            let start = min(selection.location, length)
            view.text = text
            view.selectedRange = NSRange(location: start, length: min(selection.length, length - start))
            return true
        }

        private func scheduleActions(in view: UITextView) {
            if let action = parent.action, lastAction != action.id {
                DispatchQueue.main.async {
                    guard view.markedTextRange == nil, !self.composing, self.lastAction != action.id else { return }
                    self.lastAction = action.id
                    if case .reveal(let range) = action.kind {
                        guard NSMaxRange(range) <= view.text.utf16.count else { return }
                        view.selectedRange = range
                        view.scrollRangeToVisible(range)
                    } else if let (range, replacement, selection) = action.replacement(in: view.text, selection: view.selectedRange) {
                        view.selectedRange = range
                        view.insertText(replacement)
                        view.selectedRange = selection
                        view.becomeFirstResponder()
                    }
                }
            }
            if let snippet = parent.insertion {
                DispatchQueue.main.async {
                    guard view.markedTextRange == nil, !self.composing, self.parent.insertion == snippet else { return }
                    self.parent.insertion = nil
                    let source = view.text as NSString
                    let range = view.selectedRange
                    let before = range.location == 0 || source.character(at: range.location - 1) == 10 ? "" : "\n"
                    let after = NSMaxRange(range) >= source.length || source.character(at: NSMaxRange(range)) == 10 ? "" : "\n"
                    view.insertText(before + snippet + after)
                }
            }
        }

        func finishComposition(in view: UITextView) {
            guard view.markedTextRange == nil, composing || view.text != synchronizedText else { return }
            beginComposition()
            textViewDidChange(view)
        }

        func textViewDidChange(_ view: UITextView) {
            guard view.markedTextRange == nil else {
                beginComposition()
                return
            }
            let finishedComposition = composing
            composing = false
            let base = compositionBase ?? synchronizedText
            compositionBase = nil
            // A redraw repeats the last committed value. A newer binding value is a deferred reload:
            // replay what the user composed onto it rather than discarding either side.
            if finishedComposition, parent.text != synchronizedText {
                let localText = view.text ?? ""
                let merged = CompositionMerge.merge(base: base, local: localText, external: parent.text)
                if view.text != merged.text {
                    view.text = merged.text
                    view.selectedRange = NSRange(location: min(merged.cursor, merged.text.utf16.count), length: 0)
                }
                let external = parent.text
                synchronizedText = merged.text
                parent.text = merged.text
                // Only when the user's text was appended and the note really took it.
                if CompositionConflictNotice.shouldRaise(merged, external: external), parent.text == merged.text {
                    parent.onCompositionConflict()
                } else if !merged.conflicted, localText != base, parent.text == merged.text {
                    // The user's composition went into the note beside the reload: they edited it.
                    parent.onUserEdit()
                }
            } else {
                if view.text != synchronizedText { parent.onUserEdit() }
                synchronizedText = view.text
                parent.text = view.text
            }
            style(view)
            textViewDidChangeSelection(view)
            if finishedComposition { scheduleActions(in: view) }
        }

        func textViewDidChangeSelection(_ view: UITextView) {
            guard view.markedTextRange == nil else { return }
            let token = MarkdownCompletion.at(view.selectedRange, in: view.text)
            DispatchQueue.main.async { self.parent.completion(token) }
        }

        func style(_ view: UITextView) {
            guard view.markedTextRange == nil else { return }
            let storage = view.textStorage
            let size = parent.fontSize
            let base: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: size), .foregroundColor: UIColor.label]
            storage.beginEditing()
            storage.setAttributes(base, range: NSRange(location: 0, length: storage.length))
            if storage.length < 300_000 {
                for span in MarkdownStyling.spans(in: view.text) {
                    let attrs: [NSAttributedString.Key: Any]
                    switch span.role {
                    case .heading(let level): attrs = [.font: UIFont.boldSystemFont(ofSize: size * CGFloat(1.85 - 0.14 * Double(level)))]
                    case .bold: attrs = [.font: UIFont.boldSystemFont(ofSize: size)]
                    case .italic: attrs = [.font: UIFont.italicSystemFont(ofSize: size)]
                    case .code, .codeBlock, .frontmatter: attrs = [.font: UIFont.monospacedSystemFont(ofSize: size - 1, weight: .regular), .backgroundColor: UIColor.secondarySystemBackground]
                    case .strike, .taskDone: attrs = [.strikethroughStyle: NSUnderlineStyle.single.rawValue]
                    case .link, .wikilink, .url, .tag, .embed, .listMarker: attrs = [.foregroundColor: view.tintColor ?? UIColor.link]
                    case .quote, .markup, .rule: attrs = [.foregroundColor: UIColor.secondaryLabel]
                    }
                    storage.addAttributes(attrs, range: span.range)
                }
            }
            storage.endEditing()
            view.typingAttributes = base
        }
    }
}

final class MarkdownUITextView: UITextView {
    override func unmarkText() {
        let wasMarked = markedTextRange != nil
        super.unmarkText()
        // UIKit can clear the marked range without another delegate change.
        if wasMarked {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                (delegate as? MarkdownPadEditor.Coordinator)?.finishComposition(in: self)
            }
        }
    }
}
#endif
