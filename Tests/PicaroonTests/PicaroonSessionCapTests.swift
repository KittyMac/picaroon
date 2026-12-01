import XCTest
import Hitch
import Flynn

@testable import Picaroon

final class PicaroonSessionCapTests: XCTestCase {

    private func manager(_ sessionPer: UserSessionPer = .window, max: Int) -> UserSessionManager<UserSession> {
        let config = ServerConfig(address: "127.0.0.1", port: 0, sessionPer: sessionPer, maximumSessions: max)
        return UserSessionManager<UserSession>(config: config)
    }

    // A client that never comes back with its identifiers (scanner, bot, page load) leaves an unconfirmed session.
    private func unmatched(_ sessions: UserSessionManager<UserSession>) -> UserSession? {
        return sessions.get(UUID().uuidHitch, UUID().uuidHitch)
    }

    // A real client: create a session, then come back with its identifiers.
    private func confirmed(_ sessions: UserSessionManager<UserSession>) -> UserSession? {
        guard let session = sessions.get(nil, nil) else { return nil }
        return sessions.get(session.unsafeCookieSessionUUID, session.unsafeJavascriptSessionUUID)
    }

    func testNewSessionsStartUnconfirmedAndLookupConfirms() {
        for mode in [UserSessionPer.window, .browser, .api] {
            let sessions = manager(mode, max: 100)
            guard let session = sessions.get(nil, nil) else { return XCTFail() }
            XCTAssertFalse(session.unsafeIsConfirmed, "mode \(mode)")

            let cookie: Hitch? = mode == .api ? nil : session.unsafeCookieSessionUUID
            let javascript: Hitch? = mode == .browser ? nil : session.unsafeJavascriptSessionUUID
            XCTAssertTrue(sessions.get(cookie, javascript) === session, "mode \(mode)")
            XCTAssertTrue(session.unsafeIsConfirmed, "mode \(mode)")
        }
    }

    func testTokensConfirm() {
        let sessions = manager(max: 100)
        guard let session = sessions.get(nil, nil),
              let accessToken = session.unsafeIssueAccessToken() else { return XCTFail() }
        XCTAssertTrue(sessions.access(accessToken: accessToken, cookieSessionUUID: session.unsafeCookieSessionUUID) === session)
        XCTAssertTrue(session.unsafeIsConfirmed)

        guard let other = sessions.get(nil, nil),
              let reassociationToken = other.unsafeAllowReassociation() else { return XCTFail() }
        XCTAssertTrue(sessions.reassociate(reassociationToken: reassociationToken, cookieSessionUUID: nil) === other)
        XCTAssertTrue(other.unsafeIsConfirmed)
    }

    func testCapIsHeldByEvictingUnconfirmed() {
        let sessions = manager(max: 10)
        for _ in 0..<500 {
            XCTAssertNotNil(unmatched(sessions))
            XCTAssertLessThanOrEqual(sessions.numberOfUserSessions(), 10)
        }
        XCTAssertEqual(sessions.numberOfUserSessions(), 10)
    }

    func testOldestUnconfirmedIsEvictedFirst() {
        let sessions = manager(max: 3)
        guard let first = unmatched(sessions), let second = unmatched(sessions), let third = unmatched(sessions) else { return XCTFail() }

        guard let fourth = unmatched(sessions) else { return XCTFail() }
        XCTAssertEqual(first.unsafeExpirationCode, 2)
        XCTAssertEqual(second.unsafeExpirationCode, 0)
        XCTAssertEqual(third.unsafeExpirationCode, 0)
        XCTAssertEqual(fourth.unsafeExpirationCode, 0)

        _ = unmatched(sessions)
        XCTAssertEqual(second.unsafeExpirationCode, 2)
        XCTAssertEqual(third.unsafeExpirationCode, 0)
    }

    // The point of the design: a flood of unconfirmed sessions never pushes out a real client.
    func testConfirmedSessionsSurviveAFlood() {
        let sessions = manager(max: 50)
        var real: [UserSession] = []
        for _ in 0..<10 {
            guard let session = confirmed(sessions) else { return XCTFail() }
            real.append(session)
        }
        for _ in 0..<10_000 {
            _ = unmatched(sessions)
        }
        XCTAssertEqual(sessions.numberOfUserSessions(), 50)
        for session in real {
            XCTAssertTrue(sessions.get(session.unsafeCookieSessionUUID, session.unsafeJavascriptSessionUUID) === session)
            XCTAssertEqual(session.unsafeExpirationCode, 0)
        }
    }

    // A new visitor arriving mid-flood still has until N later sessions to come back and confirm.
    func testNewVisitorCanConfirmDuringAFlood() {
        let sessions = manager(max: 100)
        for _ in 0..<1_000 { _ = unmatched(sessions) }

        guard let visitor = sessions.get(nil, nil) else { return XCTFail() }
        for _ in 0..<50 { _ = unmatched(sessions) }   // the flood continues while the page loads

        XCTAssertTrue(sessions.get(visitor.unsafeCookieSessionUUID, visitor.unsafeJavascriptSessionUUID) === visitor)
        XCTAssertTrue(visitor.unsafeIsConfirmed)
        for _ in 0..<10_000 { _ = unmatched(sessions) }
        XCTAssertTrue(sessions.get(visitor.unsafeCookieSessionUUID, visitor.unsafeJavascriptSessionUUID) === visitor)
    }

    // When every session is confirmed, a new session is still admitted and the sweep trims back to the cap.
    func testAllConfirmedFallsBackToTheSweep() {
        let sessions = manager(max: 5)
        for _ in 0..<5 { XCTAssertNotNil(confirmed(sessions)) }
        XCTAssertEqual(sessions.numberOfUserSessions(), 5)

        guard let newcomer = sessions.get(nil, nil) else { return XCTFail() }
        XCTAssertEqual(sessions.numberOfUserSessions(), 6)

        sessions.checkExpiredSessions()
        XCTAssertEqual(sessions.numberOfUserSessions(), 5)
        // the sweep also prefers the unconfirmed newcomer
        XCTAssertEqual(newcomer.unsafeExpirationCode, 2)
    }

    // Insertion stays O(1) at the cap: a large flood is cheap.
    func testFloodAtTheCapIsCheap() {
        let sessions = manager(max: 1_000)
        let start = Date()
        for _ in 0..<100_000 { _ = unmatched(sessions) }
        let elapsed = abs(start.timeIntervalSinceNow)
        XCTAssertEqual(sessions.numberOfUserSessions(), 1_000)
        XCTAssertLessThan(elapsed, 10.0, "100k sessions at the cap took \(elapsed)s")
    }

    // The bookkeeping queue never grows much past the number of unconfirmed sessions.
    func testQueueStaysBounded() {
        let sessions = manager(max: 100)
        for _ in 0..<5_000 { _ = confirmed(sessions) }      // confirmed sessions leave stale entries behind
        for _ in 0..<5_000 { _ = unmatched(sessions) }
        sessions.checkExpiredSessions()
        XCTAssertLessThanOrEqual(sessions.numberOfUnconfirmedQueueEntries(), sessions.numberOfUnconfirmedSessions())
        XCTAssertLessThanOrEqual(sessions.numberOfUserSessions(), 100)
    }

    func testEndedAndRotatedSessionsAreHandled() {
        let sessions = manager(max: 3)
        guard let ended = unmatched(sessions), let rotated = sessions.get(nil, nil) else { return XCTFail() }
        sessions.end(ended)
        XCTAssertNotNil(sessions.get(rotated.unsafeCookieSessionUUID, rotated.unsafeJavascriptSessionUUID))
        XCTAssertNotNil(rotated.unsafeRotateSessionIdentifiers())

        for _ in 0..<20 { _ = unmatched(sessions) }
        // the rotated (confirmed) session survives; the ended one was not evicted a second time
        XCTAssertEqual(rotated.unsafeExpirationCode, 0)
        XCTAssertEqual(ended.unsafeExpirationCode, 4)
        XCTAssertTrue(sessions.get(rotated.unsafeCookieSessionUUID, rotated.unsafeJavascriptSessionUUID) === rotated)
    }
}
