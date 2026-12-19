import XCTest
@testable import NaruCore

/// `ConnectionPhaseMachine` with a fake clock, pinned to the controller's phase logic at 8c137c9
/// (an event-sequence run of 100 000 random engine events against a verbatim copy of the old
/// state code matched every phase change, card, hold and state field before the move).
final class ConnectionPhaseMachineTests: XCTestCase {
    func testConstants() {
        XCTAssertEqual(ConnectionPhaseMachine.unstableWindow, 30)
        XCTAssertEqual(ConnectionPhaseMachine.stableAfter, 10)
        XCTAssertEqual(ConnectionPhaseMachine.reconnectHold, 2.5)
        XCTAssertEqual(ConnectionPhaseMachine.firstFrameTimeout, 3)
        let m = ConnectionPhaseMachine()
        XCTAssertEqual(m.phase, .connecting)
        XCTAssertFalse(m.hasConnectedOnce)
        XCTAssertFalse(m.quietConnect)
    }

    /// Unstable: two automatic reconnects started less than 30 s apart (as seen from `now`).
    func testUnstableTwoWithinThirtySeconds() {
        var m = ConnectionPhaseMachine()
        m.autoReconnectStarted(now: 100)
        XCTAssertFalse(m.isUnstable(now: 100))
        m.autoReconnectStarted(now: 129.9)
        XCTAssertTrue(m.isUnstable(now: 129.9))
        XCTAssertTrue(m.isUnstable(now: 129.99))
        XCTAssertFalse(m.isUnstable(now: 130))         // the first is exactly 30 s old: not counted
        // pruning keeps an entry that is exactly 30 s old (> 30 is dropped)
        m.autoReconnectStarted(now: 159.9)
        XCTAssertEqual(m.reconnectStarts, [129.9, 159.9])
        m.autoReconnectStarted(now: 200)
        XCTAssertEqual(m.reconnectStarts, [200])
        XCTAssertFalse(m.isUnstable(now: 200))
    }

    /// Hold after connecting: 0 (first connect / quiet), 2.5 s (after an automatic reconnect),
    /// 10 s (unstable link, with the "unstable" card at once).
    func testHolds() {
        var m = ConnectionPhaseMachine()
        XCTAssertTrue(m.connectStarted())
        m.enter(.connecting)
        XCTAssertEqual(m.connected(now: 10), .init(showUnstableCard: false, holdFor: 0, firstConnect: true))
        XCTAssertTrue(m.hasConnectedOnce)
        m.enter(.connected)

        m.autoReconnectStarted(now: 20)
        m.enter(.reconnecting)
        XCTAssertEqual(m.connected(now: 22), .init(showUnstableCard: false, holdFor: 2.5, firstConnect: false))
        m.enter(.connected)

        m.autoReconnectStarted(now: 30)                  // second within 30 s: unstable
        m.enter(.reconnecting)
        XCTAssertEqual(m.connected(now: 31), .init(showUnstableCard: true, holdFor: 10, firstConnect: false))
        // unstable outranks "after reconnect" even when the phase was not reconnecting
        m.enter(.connecting)
        XCTAssertEqual(m.connected(now: 32), .init(showUnstableCard: true, holdFor: 10, firstConnect: false))
        // later than 30 s: plain connect again
        m.enter(.connecting)
        XCTAssertEqual(m.connected(now: 61), .init(showUnstableCard: false, holdFor: 0, firstConnect: false))
    }

    /// A display-mode reconnect: no "connecting" phase or card, no hold, no unstable card — once.
    func testQuietConnect() {
        var m = ConnectionPhaseMachine()
        _ = m.connectStarted()
        _ = m.connected(now: 0)
        m.enter(.connected)
        m.autoReconnectStarted(now: 1)
        m.autoReconnectStarted(now: 2)                   // unstable
        m.enter(.connected)
        m.quietReconnectRequested()
        XCTAssertFalse(m.connectStarted())
        XCTAssertFalse(m.announcesConnecting)
        XCTAssertEqual(m.connected(now: 3), .init(showUnstableCard: false, holdFor: 0, firstConnect: false))
        XCTAssertFalse(m.quietConnect)                   // used up
        XCTAssertTrue(m.connectStarted())
        XCTAssertTrue(m.announcesConnecting)
        // a failed start, an automatic reconnect or a disconnect also end it
        for end in 0..<3 {
            var q = ConnectionPhaseMachine()
            q.quietReconnectRequested()
            switch end {
            case 0: q.connectFailed()
            case 1: q.autoReconnectStarted(now: 0)
            default: q.disconnected()
            }
            XCTAssertFalse(q.quietConnect)
        }
    }

    /// The reconnecting card's text follows the engine's status while reconnecting.
    func testReconnectStatus() {
        var m = ConnectionPhaseMachine()
        m.autoReconnectStarted(now: 0)
        XCTAssertEqual(m.reconnectStatus(now: 0), .engine(""))
        m.statusChanged("Reconnecting — attempt 3 of 20")
        XCTAssertEqual(m.reconnectStatus(now: 0), .liveness(.attempt(3)))
        m.statusChanged("Waiting for the network…")
        XCTAssertEqual(m.reconnectStatus(now: 1), .liveness(.waitingForNetwork))
        m.statusChanged("Something else")
        XCTAssertEqual(m.reconnectStatus(now: 1), .engine("Something else"))
        m.autoReconnectStarted(now: 5)                   // unstable outranks liveness texts…
        m.statusChanged("Reconnecting — next attempt in 8 s")
        XCTAssertEqual(m.reconnectStatus(now: 6), .unstable)
        // …and the storm guard's countdown outranks "unstable"
        m.statusChanged("The connection was closed again right after reconnecting; retrying in 12 s")
        XCTAssertEqual(m.reconnectStatus(now: 6), .stormRetry(seconds: 12))
        // a new engine session starts without a status
        _ = m.connectStarted()
        XCTAssertEqual(m.lastStatus, "")
        XCTAssertEqual(m.reconnectStatus(now: 100), .engine(""))
    }

    func testShouldReveal() {
        let golden: [(Bool, Double, Double, Bool)] = [
            (true, 0, 0, true), (false, 0, 0, false), (false, 2.99, 0, false), (false, 3, 0, true),
            (true, 2.4, 2.5, false), (true, 2.5, 2.5, true), (false, 3, 2.5, true),
            (true, 9.9, 10, false), (false, 10, 10, true), (true, 10, 10, true),
        ]
        for (fp, el, hold, want) in golden {
            XCTAssertEqual(ConnectionPhaseMachine.shouldReveal(framePresented: fp, elapsed: el, holdFor: hold), want, "\(fp) \(el) \(hold)")
        }
    }
}
