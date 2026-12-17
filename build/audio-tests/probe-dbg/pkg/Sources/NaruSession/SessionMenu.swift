import AppKit

/// What the app target needs to build its "Session" menu: the same actions the
/// connection bar and the ⌃⌥⌘ shortcuts offer, applied to the frontmost session window.
public struct SessionMenuItem: Sendable {
    public let id: String
    public let title: String
    /// Key for a ⌃⌥⌘ shortcut (lowercase, e.g. "f"), nil for menu-only actions.
    public let key: String?
}

extension SessionManager {
    /// Actions for the app's Session menu, in display order.
    public var sessionMenuItems: [SessionMenuItem] {
        let order: [ChromeAction] = [
            .toggleFullScreen, .minimize, .toggleDisplays, .toggleHUD, .showLibrary,
            .reconnect, .disconnect, .releaseKeyboard,
            .sendCtrlAltDel, .toggleNotchArea, .toggleShortcutCapture,
        ]
        return order.map { action in
            SessionMenuItem(
                id: action.rawValue,
                title: ChromeL10n.title(action),
                key: action == .releaseKeyboard ? "\u{1B}" : action.keyEquivalent?.lowercased())
        }
    }

    /// True when a session window is the key or main window (menu validation).
    public var hasFrontSession: Bool { frontController != nil }

    /// Runs a Session-menu action on the frontmost session window.
    public func performSessionMenuAction(_ id: String) {
        guard let action = ChromeAction(rawValue: id), let controller = frontController else { return }
        controller.perform(action)
    }

    private var frontController: SessionWindowController? {
        guard let front = NSApp.keyWindow ?? NSApp.mainWindow else { return nil }
        // The connection bar and overlays live in child windows of the session window.
        return controllers.first { $0.window === front || $0.window === front.parent }
    }
}
