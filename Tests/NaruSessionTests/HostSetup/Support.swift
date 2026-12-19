import Foundation
import XCTest
@testable import HostSetupCore

/// A clock that only moves when the test says so.
@MainActor
final class VirtualClock: HostSetupClock {
    private final class Item: HostSetupTimer {
        let due: TimeInterval
        let seq: Int
        var block: (@MainActor () -> Void)?
        init(due: TimeInterval, seq: Int, block: @escaping @MainActor () -> Void) {
            self.due = due; self.seq = seq; self.block = block
        }
        func cancel() { block = nil }
    }

    private(set) var now: TimeInterval = 1000
    private var items: [Item] = []
    private var seq = 0

    @discardableResult
    func after(_ seconds: TimeInterval, _ block: @escaping @MainActor () -> Void) -> HostSetupTimer {
        seq += 1
        let item = Item(due: now + max(0, seconds), seq: seq, block: block)
        items.append(item)
        return item
    }

    /// Runs every timer due within `seconds`, in time order, moving `now` along.
    func advance(_ seconds: TimeInterval) {
        let end = now + seconds
        while true {
            items.removeAll { $0.block == nil }
            guard let next = items.filter({ $0.due <= end }).min(by: { ($0.due, $0.seq) < ($1.due, $1.seq) }) else { break }
            items.removeAll { $0 === next }
            now = max(now, next.due)
            next.block?()
        }
        now = end
    }

    /// Advances in small steps, calling `each` between them (to change the target mid-run).
    func run(until end: TimeInterval, step: TimeInterval = 0.001, each: () -> Void = {}) {
        while now < end { advance(step); each() }
    }
}

/// Records what the runner sends, with the virtual time.
@MainActor
final class RecordingTarget: HostInputTarget {
    var isConnected = true
    var connectionGeneration = 1
    var firstFrameTime: TimeInterval?
    var unicodeInputAvailable = true
    var hasFocus = true
    let clock: VirtualClock
    private(set) var log: [(t: TimeInterval, e: InjectionEvent)] = []
    private(set) var releaseCalls: [TimeInterval] = []
    /// Called after every send (the simulated host reacts to Enter here).
    var onSend: (([InjectionEvent]) -> Void)?

    init(clock: VirtualClock) {
        self.clock = clock
        firstFrameTime = clock.now - 10
    }

    func releaseHeldKeys() { releaseCalls.append(clock.now) }

    func send(_ events: [InjectionEvent]) {
        for e in events { log.append((clock.now, e)) }
        onSend?(events)
    }

    var events: [InjectionEvent] { log.map(\.e) }
}

func k(_ code: UInt32, _ down: Bool) -> InjectionEvent { .key(code, down: down) }

let winR: [InjectionEvent] = [k(HostKeyCode.leftWin, true), k(HostKeyCode.r, true), k(HostKeyCode.r, false),
                              k(HostKeyCode.leftWin, false)]
let escape: [InjectionEvent] = [k(HostKeyCode.escape, true), k(HostKeyCode.escape, false)]

func unicodeEvents(_ s: String) -> [InjectionEvent] {
    s.utf16.flatMap { [InjectionEvent.unicode($0, down: true), .unicode($0, down: false)] }
}

func tempDir(_ name: String) -> URL {
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("naru-hostsetup-tests", isDirectory: true)
    let d = base.appendingPathComponent(name + "-" + UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}
