import AppKit
import NaruCore
import SwiftUI

/// The library's public face: the app target calls exactly this.
///
/// Environment overrides (for tests and demos; read once, when `shared` is first used):
/// - `NARU_LIBRARY_DIR` — directory holding `connections.json` instead of
///   `~/Library/Application Support/Naru`.
/// - `NARU_IN_MEMORY_CREDENTIALS=1` — keep passwords in memory, never touch the Keychain.
@MainActor
public final class LibraryController {
    public static let shared = LibraryController()

    let credentials: CredentialStoring
    let store: ConnectionStore
    let model: LibraryViewModel

    private var installed = false
    private var libraryWindow: LibraryWindow?
    private var settingsWindow: NSWindow?
    private var terminateObserver: NSObjectProtocol?

    private init() {
        let environment = ProcessInfo.processInfo.environment
        let credentials: CredentialStoring = environment["NARU_IN_MEMORY_CREDENTIALS"] == "1"
            ? InMemoryCredentialStore()
            : KeychainCredentialStore()
        let directory = environment["NARU_LIBRARY_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            ?? ConnectionStore.defaultDirectory
        self.credentials = credentials
        self.store = ConnectionStore(directory: directory, credentials: credentials)
        self.model = LibraryViewModel(store: store, credentials: credentials)
    }

    /// Installs SessionHub closures (saveCredentials, sessionDidConnect, showLibrary) and loads the store.
    public func install() {
        guard !installed else { return }
        installed = true
        NaruPreferences.registerDefaults()
        store.load()

        HostTuningViews.install() // the optimizer sheet for session windows (optimizer.md)
        let hub = SessionHub.shared
        hub.saveCredentials = { [weak self] item in self?.model.saveCredentials(item) }
        hub.sessionDidConnect = { [weak self] id in self?.model.sessionDidConnect(id) }
        hub.showLibrary = { [weak self] in self?.showWindow() }

        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.store.flush() }
        }
    }

    /// Shows (creating if needed) the library window and brings it to front.
    public func showWindow() {
        install()
        let window = libraryWindow ?? makeLibraryWindow()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Handles files opened via Finder / `open` (.rdp): asks, then imports and connects.
    public func open(urls: [URL]) {
        install()
        let imported = model.importFiles(urls, connect: true)
        // Nothing to connect to: the reason is in the library's status line.
        if imported.isEmpty { showWindow() }
    }

    /// Handles `rdp://` URLs, after asking. The connection is transient (not saved); passwords are never
    /// taken from a link.
    public func open(rdpURL: URL) {
        open(rdpLink: rdpURL.absoluteString)
    }

    /// The same for a link that is still a string. Microsoft's dialect
    /// (`rdp://full%20address=s:host:3389&…`) is not a valid RFC 3986 URL —
    /// `URL(string:)` / `NSURL(string:)` return nil for it (only `CFURLCreateWithString`
    /// accepts it) — so an app that receives the raw `kAEGetURL` string can pass it here.
    public func open(rdpLink: String) {
        install()
        guard let profile = RDPURL.profile(from: rdpLink, base: NaruPreferences.newProfile()) else {
            showWindow()
            model.presentAlert(title: L10n.alertBadLinkTitle, message: L10n.alertBadLinkMessage(rdpLink))
            return
        }
        model.openExternal(profile)
        // Declined with nothing else on screen (the link launched the app): show the library.
        if SessionHub.shared.activeSessions.isEmpty { showWindow() }
    }

    public func newConnection() {
        showWindow()
        model.newConnection()
    }

    /// Open panel; imports without connecting and selects the new rows.
    public func importRDPFiles() {
        showWindow()
        model.importWithPanel()
    }

    public func focusQuickConnect() {
        showWindow()
        model.focusQuickField?()
    }

    /// App-level preferences window.
    public func showSettings() {
        install()
        let window = settingsWindow ?? makeSettingsWindow()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Windows

    static let libraryAutosaveName = "NaruLibraryWindow"

    private func makeLibraryWindow() -> LibraryWindow {
        let window = LibraryWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.model = model
        window.title = "Naru"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.toolbarStyle = .unified
        window.contentMinSize = NSSize(width: 720, height: 560)
        window.collectionBehavior.insert(.fullScreenPrimary)

        let hosting = NSHostingController(rootView: LibraryRootView(model: model))
        hosting.sizingOptions = []
        hosting.sceneBridgingOptions = [.toolbars, .title]
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 1100, height: 700))
        window.center()
        // Restores the user's last frame (if any) and keeps saving it.
        window.setFrameAutosaveName(Self.libraryAutosaveName)

        model.window = window
        libraryWindow = window
        DispatchQueue.main.async { [weak self] in self?.model.focusQuickField?() }
        return window
    }

    private func makeSettingsWindow() -> NSWindow {
        let hosting = NSHostingController(rootView: SettingsView())
        hosting.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: hosting)
        window.title = L10n.settingsTitle
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.center()
        window.setFrameAutosaveName("NaruSettingsWindow")
        settingsWindow = window
        return window
    }

    // MARK: - Test hooks (internal)

    var libraryWindowForTesting: NSWindow? { libraryWindow }
    var settingsWindowForTesting: NSWindow? { settingsWindow }
}

/// The library window. Adds the window-wide shortcuts that are not menu items.
final class LibraryWindow: NSWindow {
    weak var model: LibraryViewModel?

    override func becomeKey() {
        super.becomeKey()
        model?.windowIsKey = true
    }

    override func resignKey() {
        super.resignKey()
        model?.windowIsKey = false
    }

    /// Return in the connection list connects, Space edits (SwiftUI's `Table` only offers
    /// double-click as its primary action). A double open from both paths is prevented by
    /// `LibraryViewModel.open`'s repeat guard.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, attachedSheet == nil, let model,
           firstResponder is NSTableView, !model.selection.isEmpty,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            switch event.keyCode {
            case 36, 76:
                model.connectSelection()
                return
            case 49 where model.selection.count == 1:
                model.editSelection()
                return
            default:
                break
            }
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let model, attachedSheet == nil else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let editingText = firstResponder is NSText
        // ⌘Return in the quick-connect field. Handled here because the SwiftUI hosting
        // view does not pass key equivalents down to an AppKit subview, so the field's
        // own `performKeyEquivalent` is never reached.
        if flags.subtracting(.numericPad) == .command, event.keyCode == 36 || event.keyCode == 76,
           let editor = firstResponder as? NSTextView, (editor.delegate as AnyObject?) is QuickSearchField {
            model.submitQuickField(save: true)
            return true
        }
        if flags == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "k", "f", "l":
                model.focusQuickField?()
                return true
            case "n":
                model.newConnection()
                return true
            case "i":
                model.editSelection()
                return true
            default:
                break
            }
            // ⌘⌫ deletes the selected connections — but not while editing text, where it
            // means "delete to the start of the line".
            if event.keyCode == 51, !editingText, !model.selection.isEmpty {
                model.deleteSelection()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}
