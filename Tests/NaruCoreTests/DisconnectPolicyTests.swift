import XCTest
@testable import NaruCore

/// Golden tables for `DisconnectPolicy`, generated from `SessionWindowController.describe`,
/// `isRemoteSignOut`, `stormRetrySeconds` and `livenessStatusText` as they were at 32808a8
/// (an equivalence run over 11 020 reasons matched the old code before it was removed).
final class DisconnectPolicyTests: XCTestCase {
    private func reason(_ info: UInt32 = 0, name: String = "", text: String = "", infoText: String = "",
                        unstable: Bool = false) -> DisconnectReason {
        DisconnectReason(errorCode: 0, errorName: name, errorText: text, errorInfo: info, infoText: infoText,
                         byUser: false, unstable: unstable)
    }

    /// errorInfo 0x0…0xD with no error name, before and after a first connect.
    func testErrorInfoTable() {
        let golden: [(UInt32, DisconnectPolicy.Kind, DisconnectPolicy.Kind)] = [
            (0x0, .generic, .connectionLost),
            (0x1, .adminDisconnect, .adminDisconnect),
            (0x2, .loggedOff, .loggedOff),
            (0x3, .idle, .idle),
            (0x4, .idle, .idle),
            (0x5, .otherUser, .otherUser),
            (0x6, .generic, .connectionLost),
            (0x7, .serverDenied, .serverDenied),
            (0x8, .generic, .connectionLost),
            (0x9, .serverDenied, .serverDenied),
            (0xA, .generic, .connectionLost),
            (0xB, .adminDisconnect, .adminDisconnect),
            (0xC, .loggedOff, .loggedOff),
            (0xD, .generic, .connectionLost),
        ]
        for (info, never, once) in golden {
            XCTAssertEqual(DisconnectPolicy.kind(reason(info), hasConnectedOnce: false), never, "0x\(String(info, radix: 16))")
            XCTAssertEqual(DisconnectPolicy.kind(reason(info), hasConnectedOnce: true), once, "0x\(String(info, radix: 16))")
            XCTAssertEqual(DisconnectPolicy.isRemoteSignOut(reason(info)), info == 0x2 || info == 0xC)
        }
        XCTAssertFalse(DisconnectPolicy.isRemoteSignOut(nil))
    }

    /// The name is matched by substring, case-insensitively, in a fixed order: the first group
    /// that matches wins, and the last group's bare "CONNECT" catches everything left with it.
    func testNameOrder() {
        let golden: [(String, DisconnectPolicy.Kind)] = [
            ("ERRCONNECT_AUTHENTICATION_FAILED", .authFailed),
            ("STATUS_LOGON_FAILURE", .authFailed),
            ("wrong_password", .authFailed),
            ("NO_SUCH_USER", .authFailed),
            ("STATUS_LOGON_TYPE_NOT_GRANTED", .authFailed),
            ("STATUS_PASSWORD_EXPIRED", .passwordExpired),
            ("PASSWORD_MUST_CHANGE", .passwordExpired),
            ("ERRCONNECT_PASSWORD_CERTAINLY_EXPIRED", .passwordExpired),
            ("ERRCONNECT_ACCESS_DENIED", .accessDenied(account: false)),
            ("STATUS_ACCOUNT_DISABLED", .accessDenied(account: true)),
            ("ACCOUNT_RESTRICTION", .accessDenied(account: true)),
            ("INSUFFICIENT_PRIVILEGES", .accessDenied(account: false)),
            ("ACCESS_DENIED_ACCOUNT_", .accessDenied(account: true)),
            ("ERRCONNECT_DNS_NAME_NOT_FOUND", .dns),
            ("ERRCONNECT_TLS_CONNECT_FAILED", .tls),
            ("ERRCONNECT_SECURITY_NEGO_CONNECT_FAILED", .tls),
            ("SECURITY_NEGOTIATION", .tls),
            ("dns_tls", .dns),
            ("LOGON_FAILURE_DNS", .authFailed),
            ("TARGET_BOOTING", .booting),
            ("ERRCONNECT_CONNECT_FAILED", .network),
            ("ERRCONNECT_CONNECT_TRANSPORT_FAILED", .network),
            ("TRANSPORT", .network),
            ("ERRCONNECT_CONNECT_UNDEFINED", .network),
            ("ERRCONNECT_CONNECT_CANCELLED", .network),
            ("ERRCONNECT_POST_CONNECT_FAILED", .network),
            ("xconnecty", .network),
            ("ERRINFO_SOMETHING", .generic),
            ("", .generic),
        ]
        for (name, kind) in golden {
            XCTAssertEqual(DisconnectPolicy.kind(reason(name: name), hasConnectedOnce: false), kind, name)
        }
        // errorInfo outranks the name; "unstable" outranks both
        XCTAssertEqual(DisconnectPolicy.kind(reason(0x5, name: "ERRCONNECT_AUTHENTICATION_FAILED"), hasConnectedOnce: false), .otherUser)
        XCTAssertEqual(DisconnectPolicy.kind(reason(0x5, name: "X", unstable: true), hasConnectedOnce: true), .unstable)
        // no reason at all: connection lost (also before the first connect)
        XCTAssertEqual(DisconnectPolicy.kind(nil, hasConnectedOnce: false), .connectionLost)
    }

    func testAuthFailureFlag() {
        let golden: [(DisconnectPolicy.Kind, Bool)] = [
            (.authFailed, true), (.passwordExpired, true), (.accessDenied(account: true), true),
            (.accessDenied(account: false), false), (.network, false), (.unstable, false), (.connectionLost, false),
            (.generic, false), (.loggedOff, false),
        ]
        for (kind, auth) in golden { XCTAssertEqual(kind.isAuthFailure, auth, "\(kind)") }
    }

    func testDetail() {
        XCTAssertNil(DisconnectPolicy.detail(nil))
        XCTAssertNil(DisconnectPolicy.detail(reason()))
        XCTAssertEqual(DisconnectPolicy.detail(reason(name: "N", text: "e", infoText: "i")), "e — i — N")
        XCTAssertEqual(DisconnectPolicy.detail(reason(name: "N", text: "same", infoText: "same")), "same — N")
        XCTAssertEqual(DisconnectPolicy.detail(reason(infoText: "i")), "i")
        XCTAssertEqual(DisconnectPolicy.detail(reason(text: "e")), "e")
    }

    func testStormRetrySeconds() {
        let golden: [(String, Int?)] = [
            ("", nil),
            ("The connection was closed again right after reconnecting; retrying in 12 s", 12),
            ("The connection was closed again right after reconnecting; retrying in s", nil),
            ("The connection was closed again right after reconnecting", nil),
            ("retrying in 5 s", nil),
            ("x The connection was closed again right after reconnecting retrying in 7", nil),
            ("The connection was closed again right after reconnecting — retrying in 30s, retrying in 4", 30),
        ]
        for (s, n) in golden { XCTAssertEqual(DisconnectPolicy.stormRetrySeconds(s), n, s) }
    }

    func testLivenessStatus() {
        let golden: [(String, DisconnectPolicy.LivenessStatus?)] = [
            ("Waiting for the network…", .waitingForNetwork),
            ("Waiting for the network", .waitingForNetwork),
            ("waiting for the network", nil),
            ("Reconnecting — attempt 3 of 20", .attempt(3)),
            ("Reconnecting — attempt x", nil),
            ("Reconnecting — attempt 12", .attempt(12)),
            ("Reconnecting — next attempt in 8 s", .nextAttempt(seconds: 8)),
            ("Reconnecting — next attempt in ", nil),
            ("Reconnecting - attempt 3", nil),
            ("Reconnecting — attempt 99999999999999999999999", nil),
            ("Connecting…", nil),
            ("", nil),
        ]
        for (s, k) in golden { XCTAssertEqual(DisconnectPolicy.livenessStatus(s), k, s) }
    }
}
