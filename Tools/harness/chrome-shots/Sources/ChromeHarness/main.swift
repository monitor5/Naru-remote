// Harness for the session chrome (connection bar + hint) on the real displays.
// Own borderless windows only, a few seconds per run; the pointer is put back, presentation
// options reset, every window closed; preferences live in a throwaway UserDefaults suite.
//
// usage: ChromeHarness shots <outdir> <light|dark> <en|ko>
//        ChromeHarness behaviour <outdir>
import AppKit
import SwiftUI
@testable import NaruRender
@testable import NaruSession

setlinebuf(stdout)
let args = CommandLine.arguments
let mode = args.count > 1 ? args[1] : "shots"
let out = args.count > 2 ? args[2] : "out"
let appearance = args.count > 3 ? args[3] : "light"
let lang = args.count > 4 ? args[4] : "en"
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
let suiteName = "naru.chromeharness.\(getpid())"

/// Stand-in for MetalDesktopView: a fake remote desktop (maximised window with tabs at the top,
/// taskbar at the bottom); counts what would be sent to the remote.
final class DesktopStub: NSView {
    var mouseMoves = 0, mouseDowns = 0
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with e: NSEvent) { mouseMoves += 1 }
    override func mouseDown(with e: NSEvent) {
        mouseDowns += 1
        let hit = window?.contentView?.hitTest(window!.contentView!.convert(e.locationInWindow, from: nil))
        print("  stub mouseDown at \(e.locationInWindow) hitTest=\(hit.map { String(describing: type(of: $0)) } ?? "nil") clickCount=\(e.clickCount)")
    }
    override func draw(_ r: NSRect) {
        NSColor(calibratedRed: 0.13, green: 0.36, blue: 0.62, alpha: 1).setFill(); bounds.fill()
        // maximised remote window: title/tab strip at the very top
        NSColor(white: 0.93, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height - 48).fill()
        NSColor(white: 0.82, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: bounds.width, height: 40).fill()
        for i in 0..<6 {
            (i == 0 ? NSColor(white: 0.97, alpha: 1) : NSColor(white: 0.88, alpha: 1)).setFill()
            NSBezierPath(roundedRect: NSRect(x: 8 + CGFloat(i) * 210, y: 6, width: 200, height: 34), xRadius: 6, yRadius: 6).fill()
            ("Remote tab \(i + 1)" as NSString).draw(at: NSPoint(x: 24 + CGFloat(i) * 210, y: 15),
                                                     withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.black])
        }
        ("—   ☐   ✕" as NSString).draw(at: NSPoint(x: bounds.width - 120, y: 12), withAttributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.black])
        NSColor(white: 0.12, alpha: 1).setFill(); NSRect(x: 0, y: bounds.height - 48, width: bounds.width, height: 48).fill()
    }
}

final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }

@MainActor func screenFor(builtin: Bool) -> NSScreen? {
    NSScreen.screens.first { s in
        let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! CGDirectDisplayID
        return (CGDisplayIsBuiltin(id) != 0) == builtin
    }
}

@MainActor func makeWindow(_ frame: NSRect, _ screen: NSScreen) -> (KeyWindow, DesktopStub) {
    let w = KeyWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
    w.isReleasedWhenClosed = false
    w.collectionBehavior = [.fullScreenNone, .managed]
    w.hasShadow = false
    w.setFrame(frame, display: false)
    let stub = DesktopStub(frame: NSRect(origin: .zero, size: frame.size))
    stub.autoresizingMask = [.width, .height]
    let content = NSView(frame: stub.frame)
    content.addSubview(stub)
    w.contentView = content
    w.acceptsMouseMovedEvents = true
    w.makeKeyAndOrderFront(nil)
    w.makeFirstResponder(stub)
    return (w, stub)
}

/// screencapture of a rect in CG global coordinates (top-left of the main display = 0,0).
func capture(_ name: String, _ rect: CGRect) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-x", "-R\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))", "\(out)/\(name).png"]
    try? p.run(); p.waitUntilExit()
    print("captured \(name)")
}

func spin(_ s: TimeInterval) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

func cgPoint(_ cocoa: NSPoint) -> CGPoint {
    // Cocoa global (y up from the main display's bottom) -> CG global (y down from its top)
    CGPoint(x: cocoa.x, y: NSScreen.screens[0].frame.maxY - cocoa.y)
}

func post(_ type: CGEventType, _ at: CGPoint) {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: at, mouseButton: .left)?.post(tap: .cghidEventTap)
}

final class HarnessDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        Task { @MainActor in await scenario() }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    app.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
    ChromeL10n.prefersKoreanOverride = lang == "ko"
    let d = HarnessDelegate()
    app.delegate = d
    app.run()
}

@MainActor func scenario() async {
    let app = NSApplication.shared
    let userFront = NSWorkspace.shared.frontmostApplication
    let savedPointer = CGEvent(source: nil)?.location ?? .zero
    let prefs = ChromePreferences(defaults: UserDefaults(suiteName: suiteName)!)
    guard let builtin = screenFor(builtin: true) else { print("no built-in display"); exit(1) }
    app.activate(ignoringOtherApps: true)
    let inset = builtin.safeAreaInsets.top
    var windows: [NSWindow] = []
    var log: [String] = []
    func note(_ s: String) { print(s); log.append(s) }

    let chrome = SessionChromeController(preferences: prefs)
    var actions: [ChromeAction] = []
    chrome.onAction = { actions.append($0) }
    chrome.model.host = "win11.lab.example"
    chrome.model.phase = .connected
    chrome.model.grade = .good
    chrome.model.qualityDetail = ChromeL10n.qualityDetail(rtt: 4, kbps: 92_000)
    chrome.model.multiMonitorAvailable = true
    chrome.model.notchAvailable = true
    chrome.model.notchOn = true
    chrome.model.captureOn = true

    app.presentationOptions = [.hideDock, .hideMenuBar]
    app.activate(ignoringOtherApps: true)

    if mode == "shots" {
        let tag = "\(appearance)-\(lang)"
        // notch area ON: window covers the whole panel, bar starts below the camera housing
        let (w1, _) = makeWindow(builtin.frame, builtin)
        windows.append(w1)
        chrome.attach(window: w1, topInset: inset)
        chrome.model.perform(.togglePin) // keep it up for the pictures (unpinned it hides 0.8 s after the pointer leaves)
        await spin(0.6)
        chrome.reveal()
        await spin(0.5)
        capture("bar-notchOn-\(tag)", CGRect(x: 0, y: 0, width: builtin.frame.width, height: 130))
        chrome.showHintIfNeeded(on: builtin)
        await spin(0.4)
        capture("hint-notchOn-\(tag)", CGRect(x: 0, y: 0, width: builtin.frame.width, height: 200))
        chrome.hideHint()
        // notch area OFF: window below the housing
        let below = NSRect(x: builtin.frame.minX, y: builtin.frame.minY, width: builtin.frame.width, height: builtin.frame.height - inset)
        w1.setFrame(below, display: true)
        chrome.attach(window: w1, topInset: 0)
        chrome.model.phase = .reconnecting
        chrome.model.grade = .poor
        await spin(0.5)
        capture("bar-notchOff-reconnecting-\(tag)", CGRect(x: 0, y: 0, width: builtin.frame.width, height: 130))
        chrome.model.phase = .connected
    } else {
        // ---- behaviour run ----
        let below = NSRect(x: builtin.frame.minX, y: builtin.frame.minY, width: builtin.frame.width, height: builtin.frame.height - inset)
        let (w1, stub1) = makeWindow(below, builtin)
        windows.append(w1)
        chrome.attach(window: w1, topInset: 0)
        var w2: NSWindow?
        if let ext = screenFor(builtin: false) {
            let (w, _) = makeWindow(ext.frame, ext)
            windows.append(w)
            chrome.attach(window: w, topInset: 0)
            w2 = w
        }
        w1.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        await spin(0.8)
        note("active=\(app.isActive) options=\(app.currentSystemPresentationOptions.rawValue) key=\(w1.isKeyWindow)")

        // a) dwell at the top centre of the built-in (pointer in the band above the window)
        let topCentre = cgPoint(NSPoint(x: builtin.frame.midX, y: builtin.frame.maxY))
        CGWarpMouseCursorPosition(topCentre)
        post(.mouseMoved, topCentre)
        let t0 = Date()
        await spin(0.25)
        note("a) after 0.25 s at the top centre: revealed=\(chrome.isBarVisible)")
        while !chrome.isBarVisible && Date().timeIntervalSince(t0) < 2 { await spin(0.02) }
        note("a) revealed after \(String(format: "%.2f", Date().timeIntervalSince(t0))) s on \(chrome.lastRevealScreen?.localizedName ?? "-")")
        capture("behaviour-revealed-builtin", CGRect(x: 0, y: 0, width: builtin.frame.width, height: 130))

        // b) pointer away -> hides
        let mid = cgPoint(NSPoint(x: builtin.frame.midX, y: builtin.frame.midY))
        CGWarpMouseCursorPosition(mid); post(.mouseMoved, mid)
        let t1 = Date()
        while chrome.isBarVisible && Date().timeIntervalSince(t1) < 3 { await spin(0.02) }
        note("b) hidden \(String(format: "%.2f", Date().timeIntervalSince(t1))) s after the pointer left: visible=\(chrome.isBarVisible)")

        // c) corner (caption buttons) for 1.5 s -> no reveal
        let corner = cgPoint(NSPoint(x: builtin.frame.maxX - 30, y: builtin.frame.maxY))
        CGWarpMouseCursorPosition(corner); post(.mouseMoved, corner)
        await spin(1.5)
        note("c) 1.5 s in the top-right corner: revealed=\(chrome.isBarVisible)")
        // throw-and-leave: 0.3 s at the top centre, then down
        CGWarpMouseCursorPosition(topCentre); post(.mouseMoved, topCentre)
        await spin(0.3)
        CGWarpMouseCursorPosition(mid); post(.mouseMoved, mid)
        await spin(0.5)
        note("c) 0.3 s at the top centre then away: revealed=\(chrome.isBarVisible)")

        // d) the external display: bar on that display's window only
        if let ext = screenFor(builtin: false), let w2 {
            let extTop = cgPoint(NSPoint(x: ext.frame.midX, y: ext.frame.maxY))
            CGWarpMouseCursorPosition(extTop); post(.mouseMoved, extTop)
            let t2 = Date()
            while !chrome.isBarVisible && Date().timeIntervalSince(t2) < 2 { await spin(0.02) }
            note("d) external: revealed after \(String(format: "%.2f", Date().timeIntervalSince(t2))) s on \(chrome.lastRevealScreen?.localizedName ?? "-") (window on \(w2.screen?.localizedName ?? "-"))")
            let cg = CGDisplayBounds(ext.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! CGDirectDisplayID)
            capture("behaviour-revealed-external", CGRect(x: cg.minX, y: cg.minY, width: cg.width, height: 130))
            CGWarpMouseCursorPosition(mid); post(.mouseMoved, mid)
            await spin(1.2)
        }

        // e) clicks and moves over the bar: never to the session view, focus stays
        chrome.reveal()
        await spin(0.4)
        let overlay = w1.contentView!.subviews.compactMap { $0 as? ChromeOverlay }.first!
        let barView = overlay.subviews.first { !$0.isHidden }!
        let barInWindow = overlay.convert(barView.frame, to: nil)
        let barOnScreen = w1.convertToScreen(barInWindow)
        note("e) bar frame on screen \(barOnScreen)")
        let downs0 = stub1.mouseDowns, moves0 = stub1.mouseMoves
        let statusPoint = cgPoint(NSPoint(x: barOnScreen.minX + 40, y: barOnScreen.midY))
        for i in 0..<10 {
            let p = cgPoint(NSPoint(x: barOnScreen.minX + 20 + CGFloat(i) * 20, y: barOnScreen.midY))
            CGWarpMouseCursorPosition(p); post(.mouseMoved, p); await spin(0.02)
        }
        note("e) status click at \(statusPoint)")
        post(.leftMouseDown, statusPoint); post(.leftMouseUp, statusPoint)
        await spin(0.2)
        note("e) after status click: downs \(stub1.mouseDowns - downs0)")
        let pinPoint = cgPoint(NSPoint(x: barOnScreen.maxX - 23, y: barOnScreen.midY))
        let pinnedBefore = chrome.model.pinned
        post(.leftMouseDown, pinPoint); post(.leftMouseUp, pinPoint)
        await spin(0.3)
        note("e) over the bar: session view got \(stub1.mouseDowns - downs0) mouseDown, \(stub1.mouseMoves - moves0) mouseMoved; first responder is the session view: \(w1.firstResponder === stub1); window key: \(w1.isKeyWindow)")
        note("e) click on the pin button: pinned \(pinnedBefore) -> \(chrome.model.pinned); actions \(actions.map(\.rawValue))")
        // the HUD button sits at index: status | full | min | displays | library | HUD
        // f) control: the same moves outside the bar do reach the session view
        let m1 = stub1.mouseMoves
        for i in 0..<10 {
            let p = cgPoint(NSPoint(x: builtin.frame.midX + CGFloat(i) * 15, y: builtin.frame.midY))
            CGWarpMouseCursorPosition(p); post(.mouseMoved, p); await spin(0.02)
        }
        note("f) 10 moves outside the bar: session view got \(stub1.mouseMoves - m1) mouseMoved")
        if chrome.model.pinned { chrome.model.perform(.togglePin) }
        // "…" menu screenshot
        let moreX = barOnScreen.maxX - 57
        let morePoint = cgPoint(NSPoint(x: moreX, y: barOnScreen.midY))
        post(.leftMouseDown, morePoint); post(.leftMouseUp, morePoint)
        await spin(0.6)
        note("menu open: \(chrome.model.menuOpen)")
        capture("behaviour-more-menu", CGRect(x: barOnScreen.minX - 40, y: 0, width: 760, height: 380))
        // close the menu with Escape (only our app's menu is open)
        let esc = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true); esc?.post(tap: .cghidEventTap)
        CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: false)?.post(tap: .cghidEventTap)
        await spin(0.4)
        note("menu open after Esc: \(chrome.model.menuOpen); session view still first responder: \(w1.firstResponder === stub1)")

        // g) app switching: presentation options follow the active app
        note("g) before: active=\(app.isActive) system options=\(NSApp.currentSystemPresentationOptions.rawValue)")
        if let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first {
            finder.activate()
            await spin(0.8)
            note("g) Finder active: we active=\(app.isActive), our window visible=\(w1.isVisible) onActiveSpace=\(w1.isOnActiveSpace) level=\(w1.level.rawValue)")
            app.activate(ignoringOtherApps: true)
            w1.makeKeyAndOrderFront(nil)
            await spin(0.8)
            note("g) back: active=\(app.isActive) system options=\(NSApp.currentSystemPresentationOptions.rawValue) key=\(w1.isKeyWindow) firstResponder=session view \(w1.firstResponder === stub1)")
        }

        // h) window layers on screen right now
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] {
            var layers: [String: Set<Int>] = [:]
            for info in list {
                let owner = info[kCGWindowOwnerName as String] as? String ?? "?"
                let layer = info[kCGWindowLayer as String] as? Int ?? 0
                layers[owner, default: []].insert(layer)
            }
            let mine = layers[ProcessInfo.processInfo.processName] ?? []
            note("h) our window layers \(mine.sorted()); others: " + layers.filter { $0.key != ProcessInfo.processInfo.processName }
                .map { "\($0.key)=\($0.value.sorted())" }.sorted().joined(separator: ", "))
        }
        try? log.joined(separator: "\n").write(toFile: "\(out)/behaviour.log", atomically: true, encoding: .utf8)
    }

    chrome.detachAll()
    windows.forEach { $0.orderOut(nil); $0.close() }
    app.presentationOptions = []
    CGWarpMouseCursorPosition(savedPointer)
    if mode != "shots" { userFront?.activate() }
    UserDefaults.standard.removePersistentDomain(forName: suiteName)
    print("done; windows closed, pointer restored")
    exit(0)
}
