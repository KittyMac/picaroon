import Flynn
import Foundation
import Hitch

public typealias GetUserSessionCallback = (UserSession?) -> Void

public protocol AnyUserSessionManager {
    func reassociate(reassociationToken: Hitch,
                     cookieSessionUUID: Hitch?) -> UserSession?
    func access(accessToken: Hitch,
                cookieSessionUUID: Hitch?) -> UserSession?
    func get(_ cookieSessionUUID: Hitch?, _ javascriptSessionUUID: Hitch?) -> UserSession?
    func end(_ userSession: UserSession)
}

internal protocol ReassociationTokenIssuer: AnyObject {
    func issueReassociationToken(for userSession: UserSession, timeout: TimeInterval) -> Hitch?
    func issueAccessToken(for userSession: UserSession, timeout: TimeInterval, singleUse: Bool) -> Hitch?
    func cookieLifetime(for userSession: UserSession) -> TimeInterval
    func rotateIdentifiers(for userSession: UserSession) -> Bool
}

/// Session identifiers are always minted by the server. Identifiers supplied by the client
/// (cookie, Session-Id header, sid url parameter) are only ever used as lookup keys; they are
/// never used to create a new session. A cookie value is only reused for a new session when it
/// was issued by this server and still belongs to a live session (ie a second window in the same
/// browser in .window mode). A client-supplied javascript session UUID is never adopted for a new
/// session. This prevents session fixation, stops logout from silently "resurrecting" the same
/// identifiers, and stops a client from clobbering another session's index entries.
///
/// Moving a session to a client which has lost its cookie ("reassociation") requires a single-use
/// token issued by UserSession.unsafeAllowReassociation(). Knowing a session's identifiers is never
/// enough to move it.
///
/// Identifiers are rotated whenever the application changes a session's authentication or privilege
/// (UserSession.unsafeRotateSessionIdentifiers(), ie right after a successful login), so identifiers
/// known before the change never carry the new privilege.
public class UserSessionManager<T: UserSession>: AnyUserSessionManager, ReassociationTokenIssuer {

    private let config: ServerConfig

    private var sessionsByJavascriptSessionUUID: [Hitch: UserSession] = [:]
    // In .window mode many sessions (one per window) legitimately share the same cookie
    private var sessionsByCookieSessionUUID: [Hitch: [UserSession]] = [:]
    private var sessionsByCombinedSessionUUID: [Hitch: UserSession] = [:]

    private struct ReassociationToken {
        weak var userSession: UserSession?
        let expiresEpoch: TimeInterval
    }
    private var reassociationTokens: [Hitch: ReassociationToken] = [:]
    private var reassociationTokenBySession: [ObjectIdentifier: Hitch] = [:]

    // Access tokens let a navigation (file download, link, iframe), which cannot carry the Session-Id
    // header, reach the session that issued it. Kept apart from reassociation tokens so neither kind can
    // ever be redeemed as the other.
    private struct AccessToken {
        weak var userSession: UserSession?
        let expiresEpoch: TimeInterval
        let singleUse: Bool
    }
    private var accessTokens: [Hitch: AccessToken] = [:]
    private var accessTokensBySession: [ObjectIdentifier: [Hitch]] = [:]
    static var maximumAccessTokensPerSession: Int { return 64 }

    private var lock = NSLock()

    // Unconfirmed sessions in creation order, oldest first. A lookup that finds a session confirms it, so
    // an unconfirmed session has never been used since it was created: the oldest unconfirmed session is
    // the least recently used one. Entries are removed lazily (skipped when popped, compacted by the
    // periodic sweep), keeping both insertion and eviction O(1).
    private struct UnconfirmedEntry {
        weak var userSession: UserSession?
    }
    private var unconfirmedQueue: [UnconfirmedEntry] = []
    private var unconfirmedQueueHead = 0

    class func combined(_ cookieSessionUUID: Hitch, _ javascriptSessionUUID: Hitch) -> Hitch {
        let combined = Hitch(capacity: 80)
        combined.append(cookieSessionUUID)
        combined.append(.pipe)
        combined.append(javascriptSessionUUID)
        return combined
    }

    /// Returns the identifier only if it is shaped exactly like a UUID string
    /// (8-4-4-4-12 hex digits). Anything else from the client is treated as absent.
    class func validated(_ uuid: Hitch?) -> Hitch? {
        guard let uuid = uuid, uuid.count == 36 else { return nil }
        for idx in 0..<36 {
            let char = uuid[idx]
            switch idx {
            case 8, 13, 18, 23:
                if char != .minus { return nil }
            default:
                let isHex = (char >= .zero && char <= .nine) ||
                            (char >= .A && char <= .F) ||
                            (char >= .a && char <= .f)
                if isHex == false { return nil }
            }
        }
        return uuid
    }

    init(config: ServerConfig) {
        self.config = config

        Flynn.Timer(timeInterval: 30, immediate: false, repeats: true, Flynn.any) { [weak self] _ in
            self?.checkExpiredSessions()
        }
    }

    public func numberOfUserSessions() -> Int {
        lock.lock()
        defer {
            lock.unlock()
        }
        return sessionsByCombinedSessionUUID.count
    }

    // MARK: - Index maintenance (call with lock held)

    private func unsafeIndex(_ userSession: UserSession) {
        userSession.unsafeReassociationIssuer = self
        sessionsByCombinedSessionUUID[userSession.unsafeSessionUUID] = userSession
        sessionsByJavascriptSessionUUID[userSession.unsafeJavascriptSessionUUID] = userSession
        sessionsByCookieSessionUUID[userSession.unsafeCookieSessionUUID, default: []].append(userSession)
    }

    /// Removes the session from the indexes and revokes its outstanding tokens.
    private func unsafeUnindex(_ userSession: UserSession) {
        unsafeRevokeReassociationToken(for: userSession)
        unsafeRevokeAccessTokens(for: userSession)
        unsafeRemoveIndexEntries(userSession)
    }

    /// Removes index entries only if they point at this exact session, so removing one
    /// session can never drop another session's entry that happens to share a key.
    private func unsafeRemoveIndexEntries(_ userSession: UserSession) {
        let sessionUUID = userSession.unsafeSessionUUID
        if sessionsByCombinedSessionUUID[sessionUUID] === userSession {
            sessionsByCombinedSessionUUID.removeValue(forKey: sessionUUID)
        }

        let javascriptSessionUUID = userSession.unsafeJavascriptSessionUUID
        if sessionsByJavascriptSessionUUID[javascriptSessionUUID] === userSession {
            sessionsByJavascriptSessionUUID.removeValue(forKey: javascriptSessionUUID)
        }

        let cookieSessionUUID = userSession.unsafeCookieSessionUUID
        if var sessions = sessionsByCookieSessionUUID[cookieSessionUUID] {
            sessions.removeAll { $0 === userSession }
            if sessions.isEmpty {
                sessionsByCookieSessionUUID.removeValue(forKey: cookieSessionUUID)
            } else {
                sessionsByCookieSessionUUID[cookieSessionUUID] = sessions
            }
        }
    }

    /// A cookie UUID may be reused only if this server issued it and it is still held by a live session.
    private func unsafeIsLiveCookie(_ cookieSessionUUID: Hitch?) -> Bool {
        guard let cookieSessionUUID = cookieSessionUUID else { return false }
        return sessionsByCookieSessionUUID[cookieSessionUUID]?.isEmpty == false
    }

    // MARK: - Public API

    private func unsafeIsIndexed(_ userSession: UserSession) -> Bool {
        return sessionsByCombinedSessionUUID[userSession.unsafeSessionUUID] === userSession
    }

    // MARK: - Reassociation tokens

    private func unsafeRevokeReassociationToken(for userSession: UserSession) {
        if let token = reassociationTokenBySession.removeValue(forKey: ObjectIdentifier(userSession)) {
            reassociationTokens.removeValue(forKey: token)
        }
    }

    func issueReassociationToken(for userSession: UserSession, timeout: TimeInterval) -> Hitch? {
        lock.lock()
        defer {
            lock.unlock()
        }

        guard unsafeIsIndexed(userSession) else { return nil }

        // only one outstanding token per session
        unsafeRevokeReassociationToken(for: userSession)

        let token = UUID().uuidHitch
        reassociationTokens[token] = ReassociationToken(userSession: userSession,
                                                        expiresEpoch: Date().timeIntervalSince1970 + max(0, timeout))
        reassociationTokenBySession[ObjectIdentifier(userSession)] = token
        return token
    }

    /// Redeems a reassociation token. The token is consumed whether or not redemption succeeds.
    /// On success both of the session's identifiers are rotated: the javascript UUID is always newly
    /// minted, and the cookie UUID is the client's only if we issued it and it is still live.
    /// The new identifiers reach the client via the Set-Cookie (and, for .api, Session-Id) headers
    /// of the response; in .window mode the response to the sid request must hand the new
    /// javascript UUID to the page.
    public func reassociate(reassociationToken: Hitch,
                            cookieSessionUUID: Hitch?) -> UserSession? {
        lock.lock()
        defer {
            lock.unlock()
        }

        guard let reassociationToken = Self.validated(reassociationToken),
              let entry = reassociationTokens.removeValue(forKey: reassociationToken) else { return nil }

        guard let userSession = entry.userSession else { return nil }
        reassociationTokenBySession.removeValue(forKey: ObjectIdentifier(userSession))

        guard Date().timeIntervalSince1970 <= entry.expiresEpoch,
              unsafeIsIndexed(userSession) else { return nil }

        let cookieSessionUUID = Self.validated(cookieSessionUUID)
        let newCookieSessionUUID = unsafeIsLiveCookie(cookieSessionUUID) ? cookieSessionUUID! : UUID().uuidHitch

        //print("REASSOCIATING SESSION: \(userSession.unsafeSessionUUID) -> \(newCookieSessionUUID)")

        userSession.unsafeExpirationCode = 3
        unsafeUnindex(userSession)
        userSession.unsafeUpdateSessionUUIDs(newCookieSessionUUID, UUID().uuidHitch)
        unsafeIndex(userSession)

        userSession.unsafeIsConfirmed = true
        return userSession
    }

    // MARK: - Identifier rotation

    /// Gives the session brand-new identifiers, so any identifiers known before now stop reaching it.
    /// Call it when the session's authentication or privilege changes (login, logout, elevation); see
    /// UserSession.unsafeRotateSessionIdentifiers().
    ///
    /// The session gets a new javascript UUID and a new cookie UUID, and its outstanding reassociation
    /// and access tokens are revoked. In .window mode the cookie is shared by every window of the
    /// browser, so the other sessions holding the old cookie move to the new one too (keeping their own
    /// javascript UUIDs and tokens): the browser only ever holds one cookie value, and once the response
    /// to this request sets the new one, those windows must still be found by it. Returns false if the
    /// session is no longer live.
    func rotateIdentifiers(for userSession: UserSession) -> Bool {
        lock.lock()
        defer {
            lock.unlock()
        }

        guard unsafeIsIndexed(userSession) else { return false }

        let oldCookieSessionUUID = userSession.unsafeCookieSessionUUID
        let newCookieSessionUUID = UUID().uuidHitch
        let siblings = (sessionsByCookieSessionUUID[oldCookieSessionUUID] ?? []).filter { $0 !== userSession }

        unsafeUnindex(userSession)
        userSession.unsafeUpdateSessionUUIDs(newCookieSessionUUID, UUID().uuidHitch)
        unsafeIndex(userSession)

        for sibling in siblings {
            unsafeRemoveIndexEntries(sibling)
            sibling.unsafeUpdateSessionUUIDs(newCookieSessionUUID, sibling.unsafeJavascriptSessionUUID)
            unsafeIndex(sibling)
        }

        return true
    }

    // MARK: - Cookie lifetime

    /// How long the browser should keep this session's cookie (its Max-Age). The cookie is shared by every
    /// session using it (in .window mode: every tab, plus the throwaway session each page load creates),
    /// so it must outlive the longest-lived of them, not just the one sending this response. Otherwise a
    /// default 1 hour session's response would cut short a tab whose session was extended (ie to 24 hours
    /// after login). Every session response renews it, so it never expires before an active session does.
    func cookieLifetime(for userSession: UserSession) -> TimeInterval {
        lock.lock()
        defer {
            lock.unlock()
        }

        var lifetime = userSession.unsafeSessionActivityTimeout()
        if let sharing = sessionsByCookieSessionUUID[userSession.unsafeCookieSessionUUID] {
            for other in sharing {
                lifetime = max(lifetime, other.unsafeSessionActivityTimeout())
            }
        }
        return lifetime
    }

    // MARK: - Access tokens

    private func unsafeRevokeAccessTokens(for userSession: UserSession) {
        if let tokens = accessTokensBySession.removeValue(forKey: ObjectIdentifier(userSession)) {
            for token in tokens {
                accessTokens.removeValue(forKey: token)
            }
        }
    }

    private func unsafeRemoveAccessToken(_ token: Hitch, _ userSession: UserSession?) {
        accessTokens.removeValue(forKey: token)
        guard let userSession = userSession else { return }
        let key = ObjectIdentifier(userSession)
        if var tokens = accessTokensBySession[key] {
            tokens.removeAll { $0 == token }
            accessTokensBySession[key] = tokens.isEmpty ? nil : tokens
        }
    }

    func issueAccessToken(for userSession: UserSession, timeout: TimeInterval, singleUse: Bool) -> Hitch? {
        lock.lock()
        defer {
            lock.unlock()
        }

        guard unsafeIsIndexed(userSession) else { return nil }

        let key = ObjectIdentifier(userSession)
        var tokens = accessTokensBySession[key] ?? []

        // bound the memory any one session can pin; the oldest outstanding token goes first
        while tokens.count >= Self.maximumAccessTokensPerSession {
            accessTokens.removeValue(forKey: tokens.removeFirst())
        }

        let token = UUID().uuidHitch
        accessTokens[token] = AccessToken(userSession: userSession,
                                          expiresEpoch: Date().timeIntervalSince1970 + max(0, timeout),
                                          singleUse: singleUse)
        tokens.append(token)
        accessTokensBySession[key] = tokens
        return token
    }

    /// Routes a request carrying an access token to the session which issued it. Unlike reassociation the
    /// session is not moved and its identifiers are not rotated, and the request must carry that session's
    /// own cookie: a leaked url is useless from any other browser. A failed attempt (wrong or missing
    /// cookie) does not consume the token; a successful one does only if it was issued single use.
    public func access(accessToken: Hitch,
                       cookieSessionUUID: Hitch?) -> UserSession? {
        lock.lock()
        defer {
            lock.unlock()
        }

        guard let accessToken = Self.validated(accessToken),
              let entry = accessTokens[accessToken] else { return nil }

        guard let userSession = entry.userSession,
              Date().timeIntervalSince1970 <= entry.expiresEpoch,
              unsafeIsIndexed(userSession) else {
            unsafeRemoveAccessToken(accessToken, entry.userSession)
            return nil
        }

        guard let cookieSessionUUID = Self.validated(cookieSessionUUID),
              cookieSessionUUID == userSession.unsafeCookieSessionUUID else { return nil }

        if entry.singleUse {
            unsafeRemoveAccessToken(accessToken, userSession)
        }
        userSession.unsafeIsConfirmed = true
        return userSession
    }

    internal func checkExpiredSessions() {
        lock.lock()

        // Remove any inactive sessions
        for userSession in sessionsByCombinedSessionUUID.values where userSession.unsafeIsExpired() {
            userSession.unsafeExpirationCode = 1
            unsafeUnindex(userSession)
            ConnectionManager_CloseConnection(session: userSession)
        }

        // Remove expired reassociation tokens
        let now = Date().timeIntervalSince1970
        for (token, entry) in reassociationTokens where entry.expiresEpoch < now || entry.userSession == nil {
            reassociationTokens.removeValue(forKey: token)
            if let userSession = entry.userSession {
                reassociationTokenBySession.removeValue(forKey: ObjectIdentifier(userSession))
            }
        }

        // Remove expired access tokens
        for (token, entry) in accessTokens where entry.expiresEpoch < now || entry.userSession == nil {
            unsafeRemoveAccessToken(token, entry.userSession)
        }

        // Over the cap: unconfirmed sessions go first (least recently used first), then confirmed
        // sessions with the soonest inactivity timeouts
        while sessionsByCombinedSessionUUID.count > config.maximumSessions && unsafeEvictOldestUnconfirmed() {
        }
        if sessionsByCombinedSessionUUID.count > config.maximumSessions {
            let sorted = sessionsByCombinedSessionUUID.values.sorted(by: {  $0.unsafeActivityTimeoutEpoch() < $1.unsafeActivityTimeoutEpoch() })
            var idx = 0
            while sessionsByCombinedSessionUUID.count > config.maximumSessions && idx < sorted.count {
                let userSession = sorted[idx]
                idx += 1
                userSession.unsafeExpirationCode = 2
                unsafeUnindex(userSession)
                ConnectionManager_CloseConnection(session: userSession)
            }
        }

        unsafeCompactUnconfirmedQueue()

        lock.unlock()
    }

    public func get(_ cookieSessionUUID: Hitch?,
                    _ javascriptSessionUUID: Hitch?) -> UserSession? {
        lock.lock()
        defer {
            lock.unlock()
        }

        let cookieSessionUUID = Self.validated(cookieSessionUUID)
        let javascriptSessionUUID = Self.validated(javascriptSessionUUID)

        // happy path 1: we have a session UUID match and that's all we care about
        if config.sessionPer == .api,
           let javascriptSessionUUID = javascriptSessionUUID,
           let userSession = sessionsByJavascriptSessionUUID[javascriptSessionUUID] {
            //print("HAPPY PATH 1: \(userSession.unsafeSessionUUID)")
            userSession.unsafeIsConfirmed = true
            return userSession
        }

        // happy path 2: we have both cookies, and we have a user session which matches that unique session UUID
        if let cookieSessionUUID = cookieSessionUUID,
           let javascriptSessionUUID = javascriptSessionUUID,
           let userSession = sessionsByCombinedSessionUUID[Self.combined(cookieSessionUUID, javascriptSessionUUID)] {
            //print("HAPPY PATH 2: \(userSession.unsafeSessionUUID)")
            userSession.unsafeIsConfirmed = true
            return userSession
        }

        // happy path 3: we have a cookie session UUID match
        if config.sessionPer == .browser,
           let cookieSessionUUID = cookieSessionUUID,
           let userSession = sessionsByCookieSessionUUID[cookieSessionUUID]?.first {
            //print("HAPPY PATH 3: \(userSession.unsafeSessionUUID)")
            userSession.unsafeIsConfirmed = true
            return userSession
        }

        // Note: knowing a session's javascript UUID is not enough to move it to a new cookie; that
        // requires a reassociation token (see reassociate(reassociationToken:cookieSessionUUID:))

        // Otherwise, this must be a new incoming session. Its identifiers are minted here; the only
        // client value we keep is a cookie we issued that is still live (another window, same browser).
        // At the session cap, make room by evicting the least recently used unconfirmed session. If every
        // session is confirmed, the new one is still created and the periodic sweep trims back to the cap.
        if sessionsByCombinedSessionUUID.count >= config.maximumSessions {
            unsafeEvictOldestUnconfirmed()
        }

        let newCookieSessionUUID = unsafeIsLiveCookie(cookieSessionUUID) ? cookieSessionUUID! : UUID().uuidHitch
        let userSession = T(cookieSessionUUID: newCookieSessionUUID,
                            javascriptSessionUUID: UUID().uuidHitch,
                            sessionActivityTimeout: config.sessionActivityTimeout)
        //print("CREATING NEW USER SESSION: \(userSession.unsafeSessionUUID)")
        userSession.unsafeIsConfirmed = false
        unconfirmedQueue.append(UnconfirmedEntry(userSession: userSession))
        unsafeIndex(userSession)
        return userSession
    }

    // MARK: - Unconfirmed sessions (call with lock held)

    private func unsafeIsPendingUnconfirmed(_ userSession: UserSession?) -> Bool {
        guard let userSession = userSession else { return false }
        return userSession.unsafeIsConfirmed == false && unsafeIsIndexed(userSession)
    }

    /// Evicts the oldest session which is still unconfirmed. Returns false if there is none.
    @discardableResult
    private func unsafeEvictOldestUnconfirmed() -> Bool {
        while unconfirmedQueueHead < unconfirmedQueue.count {
            let userSession = unconfirmedQueue[unconfirmedQueueHead].userSession
            unconfirmedQueue[unconfirmedQueueHead].userSession = nil
            unconfirmedQueueHead += 1

            if let userSession = userSession, unsafeIsPendingUnconfirmed(userSession) {
                userSession.unsafeExpirationCode = 2
                unsafeUnindex(userSession)
                ConnectionManager_CloseConnection(session: userSession)
                unsafeTrimUnconfirmedQueueHead()
                return true
            }
        }
        unsafeTrimUnconfirmedQueueHead()
        return false
    }

    /// Drops the consumed front of the queue once it is a large share of the storage.
    private func unsafeTrimUnconfirmedQueueHead() {
        if unconfirmedQueueHead >= 1024 && unconfirmedQueueHead * 2 >= unconfirmedQueue.count {
            unconfirmedQueue.removeFirst(unconfirmedQueueHead)
            unconfirmedQueueHead = 0
        }
    }

    /// Removes entries for sessions which were confirmed or have gone away, so the queue only ever holds
    /// about as many entries as there are unconfirmed sessions.
    private func unsafeCompactUnconfirmedQueue() {
        var compacted: [UnconfirmedEntry] = []
        compacted.reserveCapacity(unconfirmedQueue.count - unconfirmedQueueHead)
        for idx in unconfirmedQueueHead..<unconfirmedQueue.count where unsafeIsPendingUnconfirmed(unconfirmedQueue[idx].userSession) {
            compacted.append(unconfirmedQueue[idx])
        }
        unconfirmedQueue = compacted
        unconfirmedQueueHead = 0
    }

    internal func numberOfUnconfirmedQueueEntries() -> Int {
        lock.lock()
        defer {
            lock.unlock()
        }
        return unconfirmedQueue.count - unconfirmedQueueHead
    }

    internal func numberOfUnconfirmedSessions() -> Int {
        lock.lock()
        defer {
            lock.unlock()
        }
        return sessionsByCombinedSessionUUID.values.filter { $0.unsafeIsConfirmed == false }.count
    }

    public func end(_ userSession: UserSession) {
        lock.lock()

        userSession.unsafeExpirationCode = 4
        unsafeUnindex(userSession)
        ConnectionManager_CloseConnection(session: userSession)

        lock.unlock()
    }
}
