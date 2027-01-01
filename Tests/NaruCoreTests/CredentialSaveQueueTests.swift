import XCTest
@testable import NaruCore

/// `CredentialSaveQueue` golden sequences (architecture.md §6 latent bug 1). The passwords are
/// fixture labels, never real credentials; assertions compare labels and never print values.
final class CredentialSaveQueueTests: XCTestCase {
    private let profile = UUID()

    private func answer(_ password: String, user: String = "alice", remember: Bool) -> CredentialAnswer {
        CredentialAnswer(username: user, domain: "CORP", password: password, remember: remember)
    }

    /// "slot:user:password" labels of what a connect would save.
    private func saved(_ q: inout CredentialSaveQueue) -> [String] {
        q.connected().map { "\($0.isGateway ? "gateway" : "session"):\($0.username):\($0.password)" }
    }

    private func assertSaved(_ q: inout CredentialSaveQueue, _ expected: [String], file: StaticString = #filePath, line: UInt = #line) {
        let got = saved(&q)
        XCTAssertTrue(got == expected, "saved \(got.count) item(s), not the expected \(expected.count)", file: file, line: line)
    }

    func testRightFirstTimeRememberOn() {
        var q = CredentialSaveQueue()
        q.answered(.server, answer("right", remember: true), profileID: profile)
        assertSaved(&q, ["session:alice:right"])
    }

    func testRightFirstTimeRememberOff() {
        var q = CredentialSaveQueue()
        q.answered(.server, answer("right", remember: false), profileID: profile)
        assertSaved(&q, [])
    }

    /// The reported bug: a wrong password with "remember" on, then the right one with it off,
    /// used to save the wrong password on the successful connect.
    func testWrongThenRightRememberOff() {
        var q = CredentialSaveQueue()
        q.answered(.server, answer("wrong", remember: true), profileID: profile)
        XCTAssertEqual(q.authenticationFailed(), [.session])
        q.answered(.server, answer("right", remember: false), profileID: profile)
        assertSaved(&q, [])
    }

    func testWrongThenRightRememberOn() {
        var q = CredentialSaveQueue()
        q.answered(.server, answer("wrong", remember: true), profileID: profile)
        q.authenticationFailed()
        q.answered(.server, answer("right", remember: true), profileID: profile)
        assertSaved(&q, ["session:alice:right"])
    }

    /// A re-prompt inside the same attempt (no disconnect in between) also replaces the answer.
    func testRepromptReplacesEarlierAnswer() {
        var q = CredentialSaveQueue()
        q.answered(.server, answer("wrong", remember: true), profileID: profile)
        q.answered(.server, answer("right", user: "bob", remember: true), profileID: profile)
        assertSaved(&q, ["session:bob:right"])
        q.answered(.server, answer("wrong", remember: true), profileID: profile)
        q.answered(.server, answer("right", remember: false), profileID: profile)
        assertSaved(&q, [])
    }

    func testGatewayAndSession() {
        var q = CredentialSaveQueue()
        q.answered(.gateway, answer("gw", user: "gwuser", remember: true), profileID: profile)
        q.answered(.server, answer("right", remember: true), profileID: profile)
        let items = q.connected()
        XCTAssertEqual(items.map(\.isGateway), [false, true])
        XCTAssertTrue(items.allSatisfy { $0.profileID == profile })
        XCTAssertTrue(items.map(\.username) == ["alice", "gwuser"])
    }

    func testGatewayWrongThenRightRememberOff() {
        var q = CredentialSaveQueue()
        q.answered(.gateway, answer("gw-wrong", remember: true), profileID: profile)
        q.answered(.server, answer("right", remember: true), profileID: profile)
        XCTAssertEqual(q.authenticationFailed(), [.gateway, .session])
        q.answered(.gateway, answer("gw-right", remember: false), profileID: profile)
        q.answered(.server, answer("right", remember: true), profileID: profile)
        assertSaved(&q, ["session:alice:right"])
    }

    func testReconnectAfterSuccessSavesNothingAgain() {
        var q = CredentialSaveQueue()
        q.answered(.server, answer("right", remember: true), profileID: profile)
        assertSaved(&q, ["session:alice:right"])
        // automatic reconnect, or a later auth failure: nothing queued any more
        assertSaved(&q, [])
        XCTAssertEqual(q.authenticationFailed(), [])
    }

    func testUserCancelDropsSlot() {
        var q = CredentialSaveQueue()
        q.answered(.server, answer("typed", remember: true), profileID: profile)
        q.answered(.server, nil, profileID: profile)
        assertSaved(&q, [])
        // cancelling one slot keeps the other
        q.answered(.gateway, answer("gw", remember: true), profileID: profile)
        q.answered(.server, nil, profileID: profile)
        XCTAssertEqual(q.queuedSlots, [.gateway])
    }

    /// A failure that is not about credentials keeps the answer: the retry uses it again.
    func testNetworkFailureKeepsAnswerForRetry() {
        var q = CredentialSaveQueue()
        q.answered(.server, answer("right", remember: true), profileID: profile)
        // (no authenticationFailed call for a network failure)
        assertSaved(&q, ["session:alice:right"])
    }

    func testSmartcardPINNeverQueued() {
        var q = CredentialSaveQueue()
        q.answered(.smartcardPIN, answer("1234", remember: true), profileID: profile)
        XCTAssertEqual(q.queuedSlots, [])
        q.answered(.other, answer("right", remember: true), profileID: profile)
        XCTAssertEqual(q.queuedSlots, [.session])
    }
}
