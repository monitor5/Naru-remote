import AppKit

/// Lets the Mac input method (Korean, Japanese, Chinese, dead keys, …) compose text for the
/// remote. Only committed text leaves this object (through `onText`); marked
/// (in-composition) text stays local.
///
/// The view must:
/// - return `bridge.inputContext` from its `inputContext` override, so the system talks to
///   this context while the view is first responder;
/// - for each key-down where `translator.shouldUseInputMethod(keyCode:modifierFlags:
///   hasMarkedText: bridge.hasMarkedText)` is true, call `bridge.handle(event)`; if it
///   returns true the event is done, otherwise pass it to `translator.keyDown`;
/// - call `discardMarkedText()` on focus loss / disconnect / settings change.
///
/// Seam note: `NSTextInputClient` requires a method `hasMarkedText()`, and Swift forbids a
/// property and a zero-argument method with the same name. To keep `var hasMarkedText`, the
/// protocol is implemented by a private inner object (`Client`) that the owned
/// `NSTextInputContext` talks to; `TextInputBridge` itself is a plain `NSObject`.
@MainActor final class TextInputBridge: NSObject {
    private let client: Client

    /// The context this bridge owns; return it from the view's `inputContext`.
    let inputContext: NSTextInputContext

    init(view: NSView, onText: @escaping (String) -> Void) {
        client = Client(view: view, onText: onText)
        inputContext = NSTextInputContext(client: client)
        super.init()
    }

    /// Offers a key-down to the input method. True if it consumed the event (composition
    /// update or committed text). False if the event should be sent as a key, including when
    /// the input method answered with a command (`insertNewline:`, `moveLeft:` …) — any text
    /// it committed first has already gone out through `onText`.
    func handle(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        if NSTextInputContext.current !== inputContext { inputContext.activate() }
        client.commandRequested = false
        let consumed = inputContext.handleEvent(event)
        let result = consumed && !client.commandRequested
        client.commandRequested = false
        return result
    }

    var hasMarkedText: Bool { client.hasMarkedText() }

    /// Drops the composition without sending it.
    func discardMarkedText() {
        client.clearMarked()
        inputContext.discardMarkedText()
    }

    // MARK: - NSTextInputClient implementation

    @MainActor private final class Client: NSObject, @preconcurrency NSTextInputClient {
        private weak var view: NSView?
        private let onText: (String) -> Void
        private var marked = NSMutableAttributedString()
        private var markedSelection = NSRange(location: 0, length: 0)
        var commandRequested = false

        init(view: NSView, onText: @escaping (String) -> Void) {
            self.view = view
            self.onText = onText
            super.init()
        }

        func clearMarked() {
            marked = NSMutableAttributedString()
            markedSelection = NSRange(location: 0, length: 0)
        }

        func insertText(_ string: Any, replacementRange: NSRange) {
            let text = Self.plainString(string)
            clearMarked()
            if !text.isEmpty { onText(text) }
        }

        func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            if let attributed = string as? NSAttributedString {
                marked = NSMutableAttributedString(attributedString: attributed)
            } else {
                marked = NSMutableAttributedString(string: Self.plainString(string))
            }
            markedSelection = selectedRange
        }

        /// "Accept the marked text as if it had been inserted normally."
        func unmarkText() {
            let text = marked.string
            clearMarked()
            if !text.isEmpty { onText(text) }
        }

        func hasMarkedText() -> Bool { marked.length > 0 }

        func markedRange() -> NSRange {
            marked.length > 0 ? NSRange(location: 0, length: marked.length)
                              : NSRange(location: NSNotFound, length: 0)
        }

        func selectedRange() -> NSRange {
            guard marked.length > 0 else { return NSRange(location: 0, length: 0) }
            let loc = min(max(markedSelection.location, 0), marked.length)
            return NSRange(location: loc, length: min(markedSelection.length, marked.length - loc))
        }

        func attributedSubstring(forProposedRange range: NSRange,
                                 actualRange: NSRangePointer?) -> NSAttributedString? {
            let clipped = NSIntersectionRange(NSRange(location: 0, length: marked.length), range)
            guard clipped.length > 0 else { return nil }
            actualRange?.pointee = clipped
            return marked.attributedSubstring(from: clipped)
        }

        func validAttributesForMarkedText() -> [NSAttributedString.Key] {
            [.underlineStyle, .markedClauseSegment]
        }

        /// The remote caret position is unknown: put the candidate window near the
        /// bottom-left of the session view (screen coordinates).
        func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
            actualRange?.pointee = range
            guard let view, let window = view.window else { return .zero }
            let inWindow = view.convert(view.bounds, to: nil)   // handles flipped views
            let anchor = NSRect(x: inWindow.minX + 16, y: inWindow.minY + 16, width: 1, height: 18)
            return window.convertToScreen(anchor)
        }

        func characterIndex(for point: NSPoint) -> Int { NSNotFound }

        /// insertNewline:, moveLeft:, deleteBackward:, cancelOperation: … are not consumed:
        /// the view sends the key itself to the remote (handle returns false).
        func doCommand(by selector: Selector) {
            commandRequested = true
        }

        private static func plainString(_ value: Any) -> String {
            if let s = value as? String { return s }
            if let a = value as? NSAttributedString { return a.string }
            return ""
        }
    }
}
