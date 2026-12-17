import AppKit
import SwiftUI

/// The search / quick-connect field. An `NSSearchField` so Return, ⌘Return, ↑, ↓ and Esc
/// can be handled exactly (SwiftUI's `TextField` does not report ⌘Return or arrows).
///
/// - typing filters the list (and pre-selects the best match),
/// - ↑ / ↓ move the list selection without leaving the field,
/// - Return connects to the selected match, or to the typed address unsaved,
/// - ⌘Return saves the typed address as a connection and connects,
/// - Esc clears the field.
struct QuickConnectField: NSViewRepresentable {
    @ObservedObject var model: LibraryViewModel

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> QuickSearchField {
        let field = QuickSearchField()
        field.placeholderString = L10n.quickFieldPlaceholder
        field.setAccessibilityLabel(L10n.quickFieldAccessibility)
        field.controlSize = .large
        field.font = .systemFont(ofSize: NSFont.systemFontSize(for: .large))
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.maximumRecents = 0
        field.focusRingType = .default
        field.lineBreakMode = .byTruncatingTail
        field.delegate = context.coordinator
        field.onCommandReturn = { [weak coordinator = context.coordinator] in
            coordinator?.submit(save: true)
        }
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        // Synchronous, so a query the model clears (Return connects) is gone from the
        // field before the next keystroke; `updateNSView` alone runs too late or not at all.
        model.showQueryInField = { [weak field, weak coordinator = context.coordinator] text in
            guard let field, coordinator?.isTyping != true else { return }
            Self.show(text, in: field)
        }
        model.focusQuickField = { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
            field.currentEditor()?.selectAll(nil)
        }
        return field
    }

    func updateNSView(_ field: QuickSearchField, context: Context) {
        context.coordinator.model = model
        guard !context.coordinator.isTyping else { return }
        Self.show(model.query, in: field)
    }

    /// Puts `text` into the field. While the field is being edited its text lives in the
    /// window's field editor, which `stringValue =` does not update — so a query cleared
    /// by the model (Return connects) would reappear with the next keystroke.
    static func show(_ text: String, in field: NSSearchField) {
        if let editor = field.currentEditor() as? NSTextView {
            // Never disturb an input-method composition (Hangul being typed).
            if editor.hasMarkedText() { return }
            if editor.string != text { editor.string = text }
        }
        if field.stringValue != text {
            field.stringValue = text
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var model: LibraryViewModel
        /// True while the user's own edit is being copied into the model.
        private(set) var isTyping = false

        init(model: LibraryViewModel) {
            self.model = model
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            guard model.query != field.stringValue else { return }
            isTyping = true
            defer { isTyping = false }
            model.query = field.stringValue
        }

        func submit(save: Bool) {
            model.submitQuickField(save: save)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                let command = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
                submit(save: command)
                return true
            case #selector(NSResponder.moveUp(_:)):
                model.moveSelection(by: -1)
                return true
            case #selector(NSResponder.moveDown(_:)):
                model.moveSelection(by: 1)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                if model.query.isEmpty { return false }
                model.query = ""
                return true
            default:
                return false
            }
        }
    }
}

final class QuickSearchField: NSSearchField {
    var onCommandReturn: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn, flags == .command, currentEditor() != nil {
            onCommandReturn?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
