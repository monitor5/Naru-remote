// Naru — a light, fast RDP client for macOS.
// The app target only wires the pieces together:
//   NaruLibraryUI  (connection list, editor, Keychain, .rdp import)
//   NaruSession    (session windows, Metal renderer, input)
//   NaruEngine     (C facade over FreeRDP)

import AppKit
import NaruLibraryUI
import NaruCore
import NaruEngine
import NaruSession

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var openedDocumentAtLaunch = false
    private var finishedLaunching = false

    /// rdp:// links are taken as raw strings: Microsoft-style links
    /// (`rdp://full%20address=s:host&…`) are not valid URLs, so AppKit never delivers them
    /// to `application(_:open:)`.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleGetURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let link = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue else { return }
        if !finishedLaunching { openedDocumentAtLaunch = true }
        DispatchQueue.main.async { LibraryController.shared.open(rdpLink: link) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureEngine()
        SessionManager.shared.install()
        LibraryController.shared.install()
        NSApp.mainMenu = MainMenu.build(target: self)
        NSWindow.allowsAutomaticWindowTabbing = true

        finishedLaunching = true
        if !openedDocumentAtLaunch {
            LibraryController.shared.showWindow()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Finder double-click on a .rdp file, `open -a Naru file.rdp`, or an rdp:// link.
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        let links = urls.filter { !$0.isFileURL }
        if !finishedLaunching { openedDocumentAtLaunch = true }
        // install() may not have run yet when the app is launched by opening a file.
        DispatchQueue.main.async {
            if !files.isEmpty { LibraryController.shared.open(urls: files) }
            for link in links { LibraryController.shared.open(rdpURL: link) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { LibraryController.shared.showWindow() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard SessionManager.shared.hasOpenSessions,
            UserDefaults.standard.object(forKey: "confirmQuitWithSessions") as? Bool ?? true
        else { return .terminateNow }

        let alert = NSAlert()
        alert.messageText = String(localized: "Quit Naru?")
        alert.informativeText = String(localized: "Open remote sessions will be disconnected.")
        alert.addButton(withTitle: String(localized: "Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        SessionManager.shared.shutdown()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: - Engine

    private func configureEngine() {
        // Trusted certificates etc. live next to the connection library.
        if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let dir = support.appendingPathComponent("Naru/Engine", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            naru_set_config_path(dir.path)
        }
        applyLogLevel()
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyLogLevel() }
        }
    }

    private func applyLogLevel() {
        // 0 off · 1 errors · 2 warnings · 3 info · 4 debug. Stored by the settings window.
        let stored = UserDefaults.standard.object(forKey: "logLevel")
        let level: Int
        switch stored {
        case let n as Int: level = n
        case let s as String:
            level = ["off": 0, "errors": 1, "warnings": 2, "info": 3, "debug": 4][s.lowercased()] ?? Int(s) ?? 1
        default: level = 1
        }
        naru_set_log_level(Int32(level))
    }

    // MARK: - Menu actions

    @objc func showLibrary(_ sender: Any?) { LibraryController.shared.showWindow() }
    @objc func newConnection(_ sender: Any?) { LibraryController.shared.newConnection() }
    @objc func quickConnect(_ sender: Any?) { LibraryController.shared.focusQuickConnect() }
    @objc func importRDPFiles(_ sender: Any?) { LibraryController.shared.importRDPFiles() }
    @objc func showSettings(_ sender: Any?) { LibraryController.shared.showSettings() }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(sessionMenuAction(_:)) {
            return SessionManager.shared.hasFrontSession
        }
        return true
    }

    @objc func sessionMenuAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        SessionManager.shared.performSessionMenuAction(id)
    }

    @objc func showAbout(_ sender: Any?) {
        let engine = String(cString: naru_freerdp_version())
        let credits = NSAttributedString(
            string: "Remote Desktop engine: FreeRDP \(engine), modified (Apache License 2.0)\nAlso includes OpenSSL, json-c, dav1d and libusb — see Naru ▸ Third-Party Notices…",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Opens the bundled notices; the full licence texts are in Resources/Licenses next to it.
    @objc func showThirdPartyNotices(_ sender: Any?) {
        guard let res = Bundle.main.resourceURL else { return }
        let notices = res.appendingPathComponent("THIRD_PARTY_NOTICES.md")
        let licenses = res.appendingPathComponent("Licenses", isDirectory: true)
        if FileManager.default.fileExists(atPath: notices.path) {
            NSWorkspace.shared.open([notices], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                    configuration: NSWorkspace.OpenConfiguration())
        }
        if FileManager.default.fileExists(atPath: licenses.path) { NSWorkspace.shared.activateFileViewerSelecting([licenses]) }
    }
}

/// The main menu, built in code (no nib in a SwiftPM executable).
@MainActor
enum MainMenu {
    static func build(target: AppDelegate) -> NSMenu {
        let main = NSMenu()

        func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = target
            return i
        }
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            top.submenu = menu
            main.addItem(top)
            return top
        }

        // App
        let services = NSMenuItem(title: String(localized: "Services"), action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        services.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        _ = submenu("Naru", [
            item(String(localized: "About Naru"), #selector(AppDelegate.showAbout(_:)), target: target),
            item(String(localized: "Third-Party Notices…"), #selector(AppDelegate.showThirdPartyNotices(_:)), target: target),
            .separator(),
            item(String(localized: "Settings…"), #selector(AppDelegate.showSettings(_:)), ",", target: target),
            .separator(),
            services,
            .separator(),
            item(String(localized: "Hide Naru"), #selector(NSApplication.hide(_:)), "h"),
            item(String(localized: "Hide Others"), #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item(String(localized: "Show All"), #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item(String(localized: "Quit Naru"), #selector(NSApplication.terminate(_:)), "q"),
        ])

        // File
        _ = submenu(String(localized: "File"), [
            item(String(localized: "New Connection…"), #selector(AppDelegate.newConnection(_:)), "n", target: target),
            item(String(localized: "Quick Connect…"), #selector(AppDelegate.quickConnect(_:)), "l", target: target),
            .separator(),
            item(String(localized: "Import .rdp Files…"), #selector(AppDelegate.importRDPFiles(_:)), "o", target: target),
            .separator(),
            item(String(localized: "Close Window"), #selector(NSWindow.performClose(_:)), "w"),
        ])

        // Edit (text fields in the library and editor need these)
        _ = submenu(String(localized: "Edit"), [
            item(String(localized: "Undo"), Selector(("undo:")), "z"),
            item(String(localized: "Redo"), Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item(String(localized: "Cut"), #selector(NSText.cut(_:)), "x"),
            item(String(localized: "Copy"), #selector(NSText.copy(_:)), "c"),
            item(String(localized: "Paste"), #selector(NSText.paste(_:)), "v"),
            item(String(localized: "Delete"), #selector(NSText.delete(_:))),
            item(String(localized: "Select All"), #selector(NSText.selectAll(_:)), "a"),
        ])

        // View
        _ = submenu(String(localized: "View"), [
            item(String(localized: "Enter Full Screen"), #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])

        // Session: the same actions as the connection bar and the ⌃⌥⌘ shortcuts, applied to
        // the frontmost session window.
        _ = submenu(String(localized: "Session"), SessionManager.shared.sessionMenuItems.map { entry in
            let i = NSMenuItem(
                title: entry.title, action: #selector(AppDelegate.sessionMenuAction(_:)),
                keyEquivalent: entry.key ?? "")
            i.keyEquivalentModifierMask = [.control, .option, .command]
            i.representedObject = entry.id
            i.target = target
            return i
        })

        // Window
        let window = submenu(String(localized: "Window"), [
            item(String(localized: "Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m"),
            item(String(localized: "Zoom"), #selector(NSWindow.performZoom(_:))),
            .separator(),
            item(String(localized: "Connections"), #selector(AppDelegate.showLibrary(_:)), "0", target: target),
            .separator(),
            item(String(localized: "Bring All to Front"), #selector(NSApplication.arrangeInFront(_:))),
        ])
        NSApp.windowsMenu = window.submenu

        return main
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
}
