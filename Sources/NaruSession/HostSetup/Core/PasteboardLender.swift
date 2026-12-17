// Host setup runtime: the manual path (method B) puts the command line on the clipboard so the
// user can paste it into Win+R or an administrator terminal on the remote PC. With clipboard
// redirection on, the session announces the Mac pasteboard to Windows, so this is the remote
// clipboard too. The user's own clipboard is saved first and put back when the flow is done —
// unless the user copied something else meanwhile (then theirs wins and nothing is restored).

import AppKit

@MainActor
final class PasteboardLender {
    let pasteboard: NSPasteboard
    private var saved: [[NSPasteboard.PasteboardType: Data]]?
    private var lentChangeCount: Int?

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var isLending: Bool { lentChangeCount != nil }

    /// Saves the current contents (once per loan) and puts `text` on the pasteboard.
    func lend(_ text: String) {
        if saved == nil {
            saved = (pasteboard.pasteboardItems ?? []).map { item in
                var d: [NSPasteboard.PasteboardType: Data] = [:]
                for t in item.types { if let data = item.data(forType: t) { d[t] = data } }
                return d
            }
        }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        lentChangeCount = pasteboard.changeCount
    }

    /// Puts the saved contents back if the pasteboard still holds what was lent.
    /// Returns true when it restored.
    @discardableResult
    func restore() -> Bool {
        defer { saved = nil; lentChangeCount = nil }
        guard let lent = lentChangeCount, let saved, pasteboard.changeCount == lent else { return false }
        pasteboard.clearContents()
        let items: [NSPasteboardItem] = saved.map { dict in
            let item = NSPasteboardItem()
            for (t, data) in dict { item.setData(data, forType: t) }
            return item
        }
        if !items.isEmpty { pasteboard.writeObjects(items) }
        return true
    }
}
