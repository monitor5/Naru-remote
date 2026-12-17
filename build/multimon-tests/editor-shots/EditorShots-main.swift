// Screenshots of the profile editor's Display tab (multi-monitor layout editor).
// In-memory credentials, a temp library dir and a throwaway UserDefaults suite: never the real
// Keychain, app support or defaults. Displays are the test Mac's original 3-display desk
// (injected), plus one remembered display that is absent.
import AppKit
import SwiftUI
import NaruModel
@testable import NaruLibraryUI

setlinebuf(stdout)
let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "shots")
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("naru-editorshots-\(getpid())")
let appearance = ProcessInfo.processInfo.environment["SHOT_APPEARANCE"] ?? "light"
let suffix = "-\(appearance)-\(L10n.prefersKorean ? "ko" : "en")"

let builtIn = EditorDisplay(uuid: "37D8832A-2D66-02CA-B9F7-8F30A301B230", name: "Built-in Retina Display",
                            frame: CGRect(x: 0, y: 0, width: 2056, height: 1329), isMain: true, hasNotch: true)
let lg = EditorDisplay(uuid: "9690311C-F054-4032-AC23-E799A4B2D901", name: "27USD35",
                       frame: CGRect(x: 0, y: 1329, width: 1920, height: 1080), isMain: false, hasNotch: false)
let msi = EditorDisplay(uuid: "4508CAD6-13E9-42C3-A7E0-22D7322C95CD", name: "MSI MP273U",
                        frame: CGRect(x: 1920, y: 1329, width: 1920, height: 1080), isMain: false, hasNotch: false)
DisplayInventory.override = [builtIn, lg, msi]

@MainActor func profile(_ name: String, _ configure: (inout DisplaySettings) -> Void) -> ConnectionProfile {
    var p = ConnectionProfile()
    p.name = name
    p.host = "win11.lab.example"
    configure(&p.display)
    return p
}

@MainActor func shoot(_ p: ConnectionProfile, _ name: String, scroll fraction: Double) {
    let defaults = UserDefaults(suiteName: "naru.editorshots.\(getpid())")!
    let store = ConnectionStore(directory: tmp, credentials: nil)
    let model = LibraryViewModel(store: store, credentials: InMemoryCredentialStore(), defaults: defaults)
    let view = ProfileEditorView(model: model, request: EditorRequest(profile: p, isNew: false, tab: .display))
    let host = NSHostingView(rootView: view)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
    window.contentView = host
    window.setFrameOrigin(NSPoint(x: -4000, y: -4000)) // off every display: nothing over the user's work
    window.orderFrontRegardless()
    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    if fraction > 0, let scroll = findScroll(host) {
        let doc = scroll.documentView!
        let maxY = doc.bounds.height - scroll.contentSize.height
        doc.scroll(NSPoint(x: 0, y: doc.isFlipped ? maxY * fraction : maxY * (1 - fraction)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    }
    let frameView = window.contentView!.superview!
    frameView.layoutSubtreeIfNeeded()
    let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds)!
    frameView.cacheDisplay(in: frameView.bounds, to: rep)
    let url = out.appendingPathComponent(name + suffix + ".png")
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
    print("saved \(url.path)")
    window.orderOut(nil)
}

func findScroll(_ v: NSView) -> NSScrollView? {
    if let s = v as? NSScrollView, (s.documentView?.bounds.height ?? 0) > s.contentSize.height + 10 { return s }
    for sub in v.subviews { if let s = findScroll(sub) { return s } }
    return nil
}

MainActor.assumeIsolated {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    NSApp.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
    let single = profile("Single") { _ in }
    let mixed = profile("Mixed") { d in
        d.monitorMode = .multi
        d.useNotchArea = true
        d.monitors = [
            MonitorEntry(displayUUID: builtIn.uuid, displayName: builtIn.name, form: .window, windowWidth: 1400, windowHeight: 900),
            MonitorEntry(displayUUID: lg.uuid, displayName: lg.name, form: .fullScreen, isPrimary: true),
            MonitorEntry(displayUUID: msi.uuid, displayName: msi.name, form: .fullScreen, columns: 2),
            MonitorEntry(displayUUID: "11111111-2222-3333-4444-555566667777", displayName: "DELL U2723QE", form: .fullScreen),
        ]
    }
    let fixed = profile("Fixed") { d in
        d.sizing = .fixed
        d.monitorMode = .multi
        d.monitors = [MonitorEntry(displayUUID: lg.uuid, displayName: lg.name, isPrimary: true)]
    }
    shoot(single, "display-single", scroll: 0)
    shoot(mixed, "display-multi-1", scroll: 0)
    shoot(mixed, "display-multi-2", scroll: 0.5)
    shoot(mixed, "display-multi-3", scroll: 1)
    shoot(fixed, "display-multi-fixed", scroll: 0)

    // LIVE hardware (no injected list): the profile remembers the original 3-display desk;
    // macOS now has only the built-in + MSI, so the 27USD35 must appear as "not connected".
    DisplayInventory.override = nil
    DisplayInventoryMonitor.shared.refreshNow()
    print("live inventory:", DisplayInventoryMonitor.shared.displays.map(\.name))
    let live = profile("Live") { d in
        d.monitorMode = .multi
        d.monitors = [
            MonitorEntry(displayUUID: builtIn.uuid, displayName: builtIn.name, form: .fullScreen),
            MonitorEntry(displayUUID: lg.uuid, displayName: lg.name, form: .fullScreen, isPrimary: true),
            MonitorEntry(displayUUID: msi.uuid, displayName: msi.name, form: .fullScreen),
        ]
    }
    shoot(live, "display-live-1", scroll: 0)
    shoot(live, "display-live-2", scroll: 0.6)

    // Monitor refresh path with an injected display list (simulated unplug / re-plug).
    var fake = [builtIn, lg, msi]
    let center = NotificationCenter()
    let m = DisplayInventoryMonitor(read: { fake }, center: center, useCoreGraphics: false, interval: 0.05)
    m.retain()
    fake = [builtIn, msi]
    for _ in 0..<200 { center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil) }
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    print("CHECK unplug auto:", m.displays.map(\.name) == ["Built-in Retina Display", "MSI MP273U"] ? "PASS" : "FAIL \(m.displays.map(\.name))",
          "triggers \(m.triggerCount) reads \(m.readCount)")
    fake = [builtIn, lg, msi]
    m.refreshNow()
    print("CHECK replug manual refresh:", m.displays.count == 3 ? "PASS" : "FAIL")
    m.release()
    try? FileManager.default.removeItem(at: tmp)
    UserDefaults.standard.removePersistentDomain(forName: "naru.editorshots.\(getpid())")
}
