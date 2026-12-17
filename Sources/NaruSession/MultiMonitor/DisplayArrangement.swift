// The AppKit side of the multi-monitor geometry: reads the Mac display arrangement
// (NSScreen + CoreGraphics) into `LocalDisplay` values and watches it for changes.
//
// NSApplication.didChangeScreenParametersNotification is noisy: it also fires for changes
// that move nothing (EDR headroom on an XDR panel — measured at hundreds per few seconds —,
// colour profile, brightness). The observer therefore never reacts to the notification itself;
// it re-reads the geometry at most every `interval` and reports only an arrangement that
// differs from the last reported one and has stayed the same for one interval (macOS
// rearranges in several steps when a display is plugged in or the main display changes).

import AppKit
import CoreGraphics
import NaruModel

enum DisplayArrangement {
    /// The current arrangement, in NSScreen order (main display first).
    @MainActor
    static func current() -> [LocalDisplay] {
        if let o = overrideForTest { return o() }
        return NSScreen.screens.compactMap(localDisplay(for:))
    }

    /// Tests: a simulated arrangement (e.g. a display unplugged); nil = the real one.
    @MainActor static var overrideForTest: (() -> [LocalDisplay])?

    @MainActor
    static func localDisplay(for screen: NSScreen) -> LocalDisplay? {
        guard let id = displayID(of: screen) else { return nil }
        let mm = CGDisplayScreenSize(id)
        let f = screen.frame
        return LocalDisplay(
            id: id, uuid: uuid(for: id),
            frame: MMRect(x: f.minX, y: f.minY, width: f.width, height: f.height),
            topInset: screen.safeAreaInsets.top, backingScale: screen.backingScaleFactor,
            physicalWidthMM: mm.width, physicalHeightMM: mm.height,
            rotation: Int(CGDisplayRotation(id)), isMain: CGDisplayIsMain(id) != 0,
            name: screen.localizedName, isBuiltIn: CGDisplayIsBuiltin(id) != 0)
    }

    static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    /// Stable identity of a display (survives reboots and re-plugging; CGDirectDisplayID
    /// does not). Falls back to "display-<id>" when CoreGraphics has none (virtual displays).
    static func uuid(for id: CGDirectDisplayID) -> String {
        guard let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
              let s = CFUUIDCreateString(nil, u) as String? else { return "display-\(id)" }
        return s
    }

    @MainActor
    static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { displayID(of: $0) == id }
    }
}

/// Watches the display arrangement (NSScreen geometry). Main thread only.
/// Triggers: didChangeScreenParameters + CGDisplay reconfiguration begin/end; settling and
/// geometry comparison by SettledChangeDetector (EDR/brightness noise never reports).
@MainActor
final class DisplayArrangementObserver {
    /// Called with the new arrangement after it changed and settled (or on a manual refresh).
    var onChange: (([LocalDisplay]) -> Void)? {
        didSet { detector.onChange = onChange }
    }
    var displays: [LocalDisplay] { detector.value }
    var notificationCount: Int { detector.triggerCount }
    var readCount: Int { detector.readCount }
    var cgCallbackCount: Int { triggers.cgBeginCount + triggers.cgEndCount }

    private let detector: SettledChangeDetector<[LocalDisplay]>
    private let triggers: DisplayChangeTriggers

    /// - Parameters:
    ///   - interval: minimum time between geometry reads, and how long a new arrangement must
    ///     stay unchanged before it is reported.
    ///   - source: where the arrangement comes from (tests inject a fake).
    ///   - useCoreGraphics: also listen to CGDisplayRegisterReconfigurationCallback.
    init(interval: TimeInterval = 0.3,
         source: @escaping @MainActor () -> [LocalDisplay] = { DisplayArrangement.current() },
         center: NotificationCenter = .default, useCoreGraphics: Bool = true) {
        detector = SettledChangeDetector(interval: interval, read: source)
        triggers = DisplayChangeTriggers(center: center, useCoreGraphics: useCoreGraphics)
        triggers.onTrigger = { [weak self] in self?.detector.trigger() }
        triggers.onBeginConfiguration = { [weak self] in self?.detector.beginConfiguration() }
        triggers.onEndConfiguration = { [weak self] in self?.detector.endConfiguration() }
    }

    func start() {
        detector.refreshNow()
        triggers.start()
    }

    func stop() {
        triggers.stop()
        detector.cancel()
    }

    /// Re-read the hardware state now (menu "Refresh Displays"); reports if it differs.
    @discardableResult
    func refreshNow() -> Bool { detector.refreshNow() }
}
