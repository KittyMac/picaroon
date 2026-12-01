import XCTest
import Hitch
import Flynn

@testable import Picaroon

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class PicaroonSessionRotationTests: XCTestCase {

    private func manager(_ sessionPer: UserSessionPer) -> UserSessionManager<UserSession> {
        let config = ServerConfig(address: "127.0.0.1", port: 0, sessionPer: sessionPer)
        return UserSessionManager<UserSession>(config: config)
    }

    // The scenario from the report: identifiers handed out before login must not reach the session after it.
    func testPreRotationIdentifiersStopWorking() {
        for mode in [UserSessionPer.window, .browser, .api] {
            let sessions = manager(mode)
            guard let session = sessions.get(nil, nil) else { return XCTFail() }
            let oldCookie = session.unsafeCookieSessionUUID
            let oldJavascript = session.unsafeJavascriptSessionUUID

            XCTAssertNotNil(session.unsafeRotateSessionIdentifiers(), "mode \(mode)")

            // the old pair, and each old identifier on its own, no longer find the session
            XCTAssertFalse(sessions.get(oldCookie, oldJavascript) === session, "mode \(mode)")
            XCTAssertFalse(sessions.get(oldCookie, nil) === session, "mode \(mode)")
            XCTAssertFalse(sessions.get(nil, oldJavascript) === session, "mode \(mode)")
        }
    }

    func testRotatedIdentifiersReachTheSameSession() {
        let lookups: [(UserSessionPer, (UserSession) -> (Hitch?, Hitch?))] = [
            (.window, { ($0.unsafeCookieSessionUUID, $0.unsafeJavascriptSessionUUID) }),
            (.browser, { ($0.unsafeCookieSessionUUID, nil) }),
            (.api, { (nil, $0.unsafeJavascriptSessionUUID) })
        ]
        for (mode, identifiers) in lookups {
            let sessions = manager(mode)
            guard let session = sessions.get(nil, nil) else { return XCTFail() }
            session.safeSessionActivityTimeout = 60 * 60 * 24

            XCTAssertNotNil(session.unsafeRotateSessionIdentifiers())

            let (cookie, javascript) = identifiers(session)
            XCTAssertTrue(sessions.get(cookie, javascript) === session, "mode \(mode)")
            // the session object and its state are kept; no extra session was created
            XCTAssertEqual(session.safeSessionActivityTimeout, 60 * 60 * 24)
            XCTAssertEqual(sessions.numberOfUserSessions(), 1, "mode \(mode)")
        }
    }

    func testBothIdentifiersAreNewAndWellFormed() {
        let sessions = manager(.window)
        guard let session = sessions.get(nil, nil) else { return XCTFail() }
        let oldCookie = session.unsafeCookieSessionUUID
        let oldJavascript = session.unsafeJavascriptSessionUUID

        let returned = session.unsafeRotateSessionIdentifiers()

        XCTAssertEqual(returned, session.unsafeJavascriptSessionUUID)
        XCTAssertNotEqual(session.unsafeCookieSessionUUID, oldCookie)
        XCTAssertNotEqual(session.unsafeJavascriptSessionUUID, oldJavascript)
        XCTAssertNotNil(UserSessionManager<UserSession>.validated(session.unsafeCookieSessionUUID))
        XCTAssertNotNil(UserSessionManager<UserSession>.validated(session.unsafeJavascriptSessionUUID))
    }

    // .window: other windows of the same browser share the cookie. They follow it to the new value and keep
    // their own javascript UUIDs, so logging in one tab does not knock out the others.
    func testOtherWindowsFollowTheCookie() {
        let sessions = manager(.window)
        guard let tab1 = sessions.get(nil, nil) else { return XCTFail() }
        guard let tab2 = sessions.get(tab1.unsafeCookieSessionUUID, nil) else { return XCTFail() }
        let oldCookie = tab1.unsafeCookieSessionUUID
        let tab2Javascript = tab2.unsafeJavascriptSessionUUID

        XCTAssertNotNil(tab1.unsafeRotateSessionIdentifiers())
        let newCookie = tab1.unsafeCookieSessionUUID

        XCTAssertEqual(tab2.unsafeCookieSessionUUID, newCookie)
        XCTAssertEqual(tab2.unsafeJavascriptSessionUUID, tab2Javascript)
        XCTAssertTrue(sessions.get(newCookie, tab2Javascript) === tab2)
        XCTAssertEqual(sessions.numberOfUserSessions(), 2)
        // (a lookup that misses mints a fresh session, so check the count before this one)
        XCTAssertFalse(sessions.get(oldCookie, tab2Javascript) === tab2)

        // a new window opened afterwards shares the new cookie
        guard let tab3 = sessions.get(newCookie, nil) else { return XCTFail() }
        XCTAssertEqual(tab3.unsafeCookieSessionUUID, newCookie)
    }

    // An unrelated browser is never touched.
    func testOtherBrowsersAreUnaffected() {
        let sessions = manager(.window)
        guard let browserA = sessions.get(nil, nil) else { return XCTFail() }
        guard let browserB = sessions.get(nil, nil) else { return XCTFail() }
        let cookieB = browserB.unsafeCookieSessionUUID
        let javascriptB = browserB.unsafeJavascriptSessionUUID

        XCTAssertNotNil(browserA.unsafeRotateSessionIdentifiers())

        XCTAssertEqual(browserB.unsafeCookieSessionUUID, cookieB)
        XCTAssertTrue(sessions.get(cookieB, javascriptB) === browserB)
    }

    // Tokens issued before the change could otherwise be redeemed for the now privileged session.
    func testRotationRevokesTheSessionsOwnTokens() {
        let sessions = manager(.window)
        guard let tab1 = sessions.get(nil, nil) else { return XCTFail() }
        guard let tab2 = sessions.get(tab1.unsafeCookieSessionUUID, nil) else { return XCTFail() }

        guard let reassociationToken = tab1.unsafeAllowReassociation(),
              let accessToken = tab1.unsafeIssueAccessToken(),
              let siblingAccessToken = tab2.unsafeIssueAccessToken() else { return XCTFail() }

        XCTAssertNotNil(tab1.unsafeRotateSessionIdentifiers())
        let newCookie = tab1.unsafeCookieSessionUUID

        XCTAssertNil(sessions.reassociate(reassociationToken: reassociationToken, cookieSessionUUID: newCookie))
        XCTAssertNil(sessions.access(accessToken: accessToken, cookieSessionUUID: newCookie))

        // the other window keeps its token, which now works with the browser's new cookie
        XCTAssertTrue(sessions.access(accessToken: siblingAccessToken, cookieSessionUUID: newCookie) === tab2)
    }

    func testTokensIssuedAfterRotationWork() {
        let sessions = manager(.window)
        guard let session = sessions.get(nil, nil) else { return XCTFail() }
        XCTAssertNotNil(session.unsafeRotateSessionIdentifiers())

        guard let token = session.unsafeIssueAccessToken() else { return XCTFail() }
        XCTAssertTrue(sessions.access(accessToken: token, cookieSessionUUID: session.unsafeCookieSessionUUID) === session)
    }

    func testRotationCanRepeat() {
        let sessions = manager(.window)
        guard let session = sessions.get(nil, nil) else { return XCTFail() }
        var seen = Set<String>([session.unsafeJavascriptSessionUUID.toString()])
        for _ in 0..<5 {
            guard let javascript = session.unsafeRotateSessionIdentifiers() else { return XCTFail() }
            XCTAssertFalse(seen.contains(javascript.toString()))
            seen.insert(javascript.toString())
            XCTAssertTrue(sessions.get(session.unsafeCookieSessionUUID, javascript) === session)
        }
        XCTAssertEqual(sessions.numberOfUserSessions(), 1)
    }

    func testEndedSessionCannotRotate() {
        let sessions = manager(.window)
        guard let session = sessions.get(nil, nil) else { return XCTFail() }
        sessions.end(session)
        XCTAssertNil(session.unsafeRotateSessionIdentifiers())
        XCTAssertEqual(sessions.numberOfUserSessions(), 0)
    }

    func testUnmanagedSessionCannotRotate() {
        XCTAssertNil(UserSession().unsafeRotateSessionIdentifiers())
    }

    // The response to the rotating request must carry the new identifiers.
    func testResponseCarriesNewIdentifiers() {
        let config = ServerConfig(address: "127.0.0.1", port: 0, sessionPer: .window)
        let sessions = UserSessionManager<UserSession>(config: config)
        guard let session = sessions.get(nil, nil) else { return XCTFail() }
        XCTAssertNotNil(session.unsafeRotateSessionIdentifiers())

        let baked = Hitch()
        HttpResponse(text: "x").process(config: config, hitch: baked, socket: nil, userSession: session)
        let text = baked.toString()
        XCTAssertTrue(text.contains("=\(session.unsafeCookieSessionUUID.toString());"), text)
        XCTAssertTrue(text.contains("Session-Id: \(session.unsafeJavascriptSessionUUID.toString())"), text)
    }

    // End to end over HTTP, mirroring the report: load the page, log in, then replay the pre-login pair.
    func testPreLoginPairIsRejectedOverHttp() {
        let expectation = XCTestExpectation(description: #function)
        let port = Int.random(in: 8000..<65500)
        let webserver = PicaroonTesting.WebServer<PicaroonTesting.WebUserSession>(port: port)
        let baseUrl = "http://127.0.0.1:\(port)/"

        let victim = PicaroonTesting.WebView()
        victim.load(url: baseUrl) { _, _, _ in
            victim.ajax(payload: "hello") { _, _, _ in
                // what an observer saw before login
                let preLoginCookies = victim.cookies
                let preLoginJavascript = victim.javascriptSessionUUID
                let preLoginActor = victim.serverActorSessionUUID
                XCTAssertNotNil(preLoginJavascript)

                victim.ajax(payload: "Server_RotatingLogin") { _, _, _ in
                    // same server side session, reached under new identifiers which the page adopted
                    XCTAssertEqual(victim.serverActorSessionUUID, preLoginActor)
                    XCTAssertNotEqual(victim.javascriptSessionUUID, preLoginJavascript)
                    XCTAssertNotEqual(victim.cookies, preLoginCookies)

                    victim.ajax(payload: "hello again") { _, _, _ in
                        XCTAssertEqual(victim.serverActorSessionUUID, preLoginActor)

                        // the observer replays the pre-login cookie and Session-Id
                        let observer = PicaroonTesting.WebView()
                        observer.cookies = preLoginCookies
                        observer.javascriptSessionUUID = preLoginJavascript
                        observer.lastUrl = baseUrl
                        observer.ajax(payload: "hello") { _, _, _ in
                            XCTAssertNotNil(observer.serverActorSessionUUID)
                            XCTAssertNotEqual(observer.serverActorSessionUUID, preLoginActor)
                            expectation.fulfill()
                        }
                    }
                }
            }
        }

        wait(for: [expectation], timeout: 30)
        _ = webserver
    }
}
