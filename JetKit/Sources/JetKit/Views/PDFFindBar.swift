#if os(macOS)
import SwiftUI

struct PDFFindBar: View {
    @Binding var query: String
    let focusRequest: Int
    let search: PDFSearch
    let close: () -> Void

    static let height: CGFloat = 44

    private var status: String {
        let results = search.results
        if results.count == 0 {
            if search.searching { return "Searching…" }
            return query.isEmpty ? "" : "No results"
        }
        return "\(results.index + 1) of \(results.count)"
    }

    var body: some View {
        HStack(spacing: 8) {
            FindField(query: $query, focusRequest: focusRequest, move: search.move, close: close)
                .frame(minWidth: 100, idealWidth: 220, maxWidth: 320)
            Text(status)
                .monospacedDigit()
                .accessibilityIdentifier("pdf-find-count")
            HStack(spacing: 6) {
                Button { search.move(-1) } label: { Image(systemName: "chevron.up") }
                    .accessibilityLabel("Previous match")
                Button { search.move(1) } label: { Image(systemName: "chevron.down") }
                    .accessibilityLabel("Next match")
            }
            .disabled(search.results.count == 0)
            Button("Done", action: close)
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        .frame(height: Self.height)
        .background(.regularMaterial)
    }
}

/// Use AppKit's field editor to select the query on every Command-F.
private struct FindField: NSViewRepresentable {
    @Binding var query: String
    let focusRequest: Int
    let move: (Int) -> Void
    let close: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Find in PDF"
        field.setAccessibilityIdentifier("pdf-find-field")
        field.setAccessibilityLabel("Find in PDF")
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.updateQuery(_:))
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if field.stringValue != query { field.stringValue = query }
        guard coordinator.focusRequest != focusRequest else { return }
        coordinator.focusRequest = focusRequest
        DispatchQueue.main.async { [weak field] in
            field?.selectText(nil)
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: FindField
        var focusRequest: Int?
        init(_ parent: FindField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { updateQuery(field) }
        }

        @objc func updateQuery(_ field: NSSearchField) {
            parent.query = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.move(NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? -1 : 1)
            case #selector(NSResponder.cancelOperation(_:)):
                parent.close()
            default:
                return false
            }
            return true
        }
    }
}
#endif
