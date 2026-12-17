// Notch-area probe for Naru: can a session window draw into the whole built-in panel,
// including the strips left/right of the camera housing (the menu-bar band), and does it get
// mouse events there? Opens ONE borderless window on the built-in display only, for a few
// seconds per variant, captures that display, then closes. Restores presentation options and
// the pointer position.
//
// build: swiftc -O -parse-as-library notch.swift -o notch
// run:   ./notch <outdir>

import AppKit
import CoreGraphics

final class PatternView: NSView {
    var moves: [NSPoint] = []
    override var isFlipped: Bool { true }
    override func draw(_ dirty: NSRect) {
        let b = bounds
        NSColor(calibratedRed: 0.1, green: 0.3, blue: 0.8, alpha: 1).setFill(); b.fill()
        // the top 38 pt band (menu-bar / camera-housing height) in red, with 50-pt ticks
        NSColor(calibratedRed: 0.9, green: 0.1, blue: 0.1, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: b.width, height: 38).fill()
        NSColor.white.setFill()
        for x in stride(from: 0, to: b.width, by: 50) { NSRect(x: x, y: 0, width: 1, height: 38).fill() }
        let attr: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold), .foregroundColor: NSColor.white]
        for x in stride(from: 0, to: b.width, by: 200) { ("x=\(Int(x))" as NSString).draw(at: NSPoint(x: x + 3, y: 12), withAttributes: attr) }
        ("NARU NOTCH PROBE — frame \(Int(b.width))x\(Int(b.height)) pt" as NSString).draw(at: NSPoint(x: 40, y: 120), withAttributes: [.font: NSFont.systemFont(ofSize: 40, weight: .bold), .foregroundColor: NSColor.white])
    }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with e: NSEvent) { moves.append(convert(e.locationInWindow, from: nil)) }
}

final class ProbeWindow: NSWindow { override var canBecomeKey: Bool { true } }

@main
final class Probe: NSObject, NSApplicationDelegate {
    static func main() {
        let app = NSApplication.shared
        let d = Probe(); app.delegate = d
        app.setActivationPolicy(.regular)
        app.run()
    }
    let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
    var screen: NSScreen!
    var displayID: CGDirectDisplayID = 0
    var window: ProbeWindow!
    var view: PatternView!
    var savedPointer = CGPoint.zero

    struct Variant { let name: String; let options: NSApplication.PresentationOptions; let level: NSWindow.Level }
    let variants: [Variant] = [
        Variant(name: "A-hideMenuBar-normal", options: [.hideDock, .hideMenuBar], level: .normal),
        Variant(name: "B-autoHideMenuBar-normal", options: [.autoHideDock, .autoHideMenuBar], level: .normal),
        Variant(name: "C-noOptions-normal", options: [], level: .normal),
        Variant(name: "D-noOptions-statusBarLevel", options: [], level: NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)),
    ]

    func applicationDidFinishLaunching(_ n: Notification) {
        guard let s = NSScreen.screens.first(where: { CGDisplayIsBuiltin(($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! CGDirectDisplayID)) != 0 }) else {
            print("no built-in display"); exit(1)
        }
        screen = s
        displayID = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! CGDirectDisplayID
        print("built-in: frame \(s.frame) visibleFrame \(s.visibleFrame) safeAreaInsets top \(s.safeAreaInsets.top)")
        print("  auxiliaryTopLeftArea \(String(describing: s.auxiliaryTopLeftArea)) auxiliaryTopRightArea \(String(describing: s.auxiliaryTopRightArea))")
        print("  backing \(s.backingScaleFactor), mode px \(CGDisplayPixelsWide(displayID))x\(CGDisplayPixelsHigh(displayID))")
        savedPointer = CGEvent(source: nil)?.location ?? .zero
        window = ProbeWindow(contentRect: s.frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: s)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenNone, .ignoresCycle]
        window.hasShadow = false
        view = PatternView(frame: NSRect(origin: .zero, size: s.frame.size))
        window.contentView = view
        window.acceptsMouseMovedEvents = true
        NSApp.activate(ignoringOtherApps: true)
        run(0)
    }

    func run(_ i: Int) {
        guard i < variants.count else { return finish() }
        let v = variants[i]
        NSApp.presentationOptions = v.options
        window.level = v.level
        window.setFrame(screen.frame, display: true)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            let f = self.window.frame
            // who is topmost at points in the top band? (Cocoa global coordinates)
            let top = self.screen.frame.maxY
            let pts: [(String, NSPoint)] = [("top-left strip", NSPoint(x: 100, y: top - 10)),
                                            ("top-right strip", NSPoint(x: self.screen.frame.maxX - 100, y: top - 10)),
                                            ("under housing", NSPoint(x: self.screen.frame.midX, y: top - 10)),
                                            ("below band", NSPoint(x: 100, y: top - 60))]
            var hits: [String] = []
            for (name, p) in pts {
                let num = NSWindow.windowNumber(at: p, belowWindowWithWindowNumber: 0)
                hits.append("\(name)=\(num == self.window.windowNumber ? "ours" : "other(\(num))")")
            }
            // pointer into the top-left strip; does the view get mouseMoved there?
            self.view.moves.removeAll()
            let target = CGPoint(x: 100, y: 10) // CG global: top-left origin of the main (built-in) display
            CGWarpMouseCursorPosition(target)
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 101, y: 11), mouseButton: .left)?.post(tap: .cghidEventTap)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                let loc = self.window.mouseLocationOutsideOfEventStream
                let path = "\(self.out)/notch-\(v.name).png"
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                var ids = [CGDirectDisplayID](repeating: 0, count: 16); var count: UInt32 = 0
                CGGetActiveDisplayList(16, &ids, &count)
                let index = (ids.prefix(Int(count)).firstIndex(of: self.displayID) ?? 0) + 1
                p.arguments = ["-x", "-D", "\(index)", path]
                try? p.run(); p.waitUntilExit()
                print("VARIANT \(v.name): window frame \(f) level \(self.window.level.rawValue) active \(NSApp.isActive) options \(NSApp.currentSystemPresentationOptions.rawValue)")
                print("  topmost: \(hits.joined(separator: ", "))")
                print("  pointer in window (pt, y up): \(loc); view mouseMoved events: \(self.view.moves.count) first \(self.view.moves.first.map { "\($0)" } ?? "-")")
                print("  capture \(path)")
                self.run(i + 1)
            }
        }
    }

    func finish() {
        window.orderOut(nil)
        window.close()
        NSApp.presentationOptions = []
        CGWarpMouseCursorPosition(savedPointer)
        print("closed; pointer restored to \(savedPointer)")
        exit(0)
    }
}
