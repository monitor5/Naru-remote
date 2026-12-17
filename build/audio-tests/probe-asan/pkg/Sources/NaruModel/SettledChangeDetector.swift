import Foundation

/// Turns a noisy "something may have changed" signal into one report per real, settled change.
///
/// Used for the Mac display arrangement: `NSApplication.didChangeScreenParametersNotification`
/// also fires for things that move nothing (EDR headroom, colour profile, brightness — measured
/// at hundreds per few seconds), and macOS rearranges in several steps when a display is plugged
/// in. So the detector never reacts to the trigger itself: it reads the value at most once per
/// `interval`, ignores reads equal to the last reported value, and reports a new value only
/// after it has stayed the same for one interval. Between a CoreGraphics "begin configuration"
/// and its end (or `maxHold`) it does not read at all.
///
/// Main thread only.
@MainActor
public final class SettledChangeDetector<Value: Equatable> {
    public var onChange: ((Value) -> Void)?
    /// The value last reported (or read at creation / by `refreshNow`).
    public private(set) var value: Value
    /// Diagnostics: triggers received and reads made.
    public private(set) var triggerCount = 0
    public private(set) var readCount = 0

    private let interval: TimeInterval
    private let maxHold: TimeInterval
    private let read: @MainActor () -> Value
    private var timer: Timer?
    private var candidate: Value?
    private var configuringSince: Date?

    public init(interval: TimeInterval = 0.3, maxHold: TimeInterval = 5, read: @escaping @MainActor () -> Value) {
        self.interval = interval
        self.maxHold = maxHold
        self.read = read
        value = read()
    }

    /// Something may have changed (a notification, a configuration end).
    public func trigger() {
        triggerCount += 1
        schedule()
    }

    /// A display reconfiguration began (CGDisplayReconfiguration begin flag): hold reads.
    public func beginConfiguration() {
        if configuringSince == nil { configuringSince = Date() }
        schedule()
    }

    /// The reconfiguration ended: read once it has settled.
    public func endConfiguration() {
        configuringSince = nil
        trigger()
    }

    /// Manual refresh: read now and report at once if different. Returns true if it changed.
    @discardableResult
    public func refreshNow() -> Bool {
        timer?.invalidate()
        timer = nil
        candidate = nil
        configuringSince = nil
        readCount += 1
        let now = read()
        guard now != value else { return false }
        value = now
        onChange?(now)
        return true
    }

    /// Stops pending work (the detector can be triggered again later).
    public func cancel() {
        timer?.invalidate()
        timer = nil
        candidate = nil
        configuringSince = nil
    }

    private func schedule() {
        guard timer == nil else { return } // a storm of triggers costs one read per interval
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.timer = nil
                self?.check()
            }
        }
        timer?.tolerance = interval * 0.2
    }

    private func check() {
        if let since = configuringSince {
            if Date().timeIntervalSince(since) < maxHold { return schedule() }
            configuringSince = nil // no end flag arrived: read anyway
        }
        readCount += 1
        let now = read()
        if now == value {
            candidate = nil // unchanged, or back to what was reported
            return
        }
        if now == candidate {
            candidate = nil
            value = now
            onChange?(now)
        } else {
            candidate = now // report once it has stayed like this for one interval
            schedule()
        }
    }
}

#if canImport(CoreGraphics)
import CoreGraphics

/// The two signals that the Mac display arrangement may have changed, wired to a detector:
///  - `NSApplicationDidChangeScreenParametersNotification` (by name, so this file needs no
///    AppKit) → `trigger()`
///  - `CGDisplayRegisterReconfigurationCallback` begin/end flags → `beginConfiguration()` /
///    `endConfiguration()` (only reads: it never changes the display configuration).
@MainActor
public final class DisplayChangeTriggers {
    public static let screenParametersNotification = Notification.Name("NSApplicationDidChangeScreenParametersNotification")

    public var onTrigger: (() -> Void)?
    public var onBeginConfiguration: (() -> Void)?
    public var onEndConfiguration: (() -> Void)?
    /// Diagnostics: CoreGraphics callbacks seen (begin and end separately).
    public private(set) var cgBeginCount = 0
    public private(set) var cgEndCount = 0

    private let center: NotificationCenter
    private let useCoreGraphics: Bool
    private var token: NSObjectProtocol?
    private var registered = false
    /// Live instances by the pointer bits handed to CoreGraphics; a callback that arrives after
    /// stop() finds nothing here instead of touching a freed object.
    fileprivate static var live: [UInt: Weak] = [:]
    fileprivate struct Weak { weak var value: DisplayChangeTriggers? }
    private var key: UInt { UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque()) }

    public init(center: NotificationCenter = .default, useCoreGraphics: Bool = true) {
        self.center = center
        self.useCoreGraphics = useCoreGraphics
    }

    public func start() {
        guard token == nil else { return }
        token = center.addObserver(forName: Self.screenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onTrigger?() }
        }
        if useCoreGraphics {
            Self.live[key] = Weak(value: self)
            registered = CGDisplayRegisterReconfigurationCallback(displayReconfigured,
                                                                  Unmanaged.passUnretained(self).toOpaque()) == .success
        }
    }

    public func stop() {
        if let token { center.removeObserver(token) }
        token = nil
        if registered {
            CGDisplayRemoveReconfigurationCallback(displayReconfigured, Unmanaged.passUnretained(self).toOpaque())
            registered = false
        }
        Self.live[key] = nil
    }

    fileprivate func cgCallback(begin: Bool) {
        if begin {
            cgBeginCount += 1
            onBeginConfiguration?()
        } else {
            cgEndCount += 1
            onEndConfiguration?()
        }
    }

    // Owners call stop() before releasing (a stale callback is ignored via `live`).
}

private func displayReconfigured(_ display: CGDirectDisplayID, _ flags: CGDisplayChangeSummaryFlags,
                                 _ userInfo: UnsafeMutableRawPointer?) {
    guard let userInfo else { return }
    let begin = flags.contains(.beginConfigurationFlag)
    // CoreGraphics calls this once per display per change; hop to the main queue (it is normally
    // already there, but that is not documented).
    let box = UInt(bitPattern: userInfo)
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            DisplayChangeTriggers.live[box]?.value?.cgCallback(begin: begin)
        }
    }
}
#endif
