import Foundation
import Security
import Synchronization
import Testing
@testable import GoogleCalendarKit

private let tokenJSON = json("""
{"access_token":"ya29.first","expires_in":3599,"refresh_token":"1//refresh-1",
 "scope":"https://www.googleapis.com/auth/calendar.calendarlist.readonly https://www.googleapis.com/auth/calendar.events.readonly",
 "token_type":"Bearer"}
""")

private let newAccountID = "100000000000000000001"
private let storedAccountID = "100000000000000000002"

private func tokenInfo(sub: String?) -> Data {
    json(sub.map { #"{"azp":"x","aud":"x","sub":"\#($0)","scope":"s","expires_in":"3599"}"# } ?? #"{"azp":"x","aud":"x","scope":"s"}"#)
}

private func revokedTokens(_ transport: StubTransport) -> [String?] {
    transport.requests(to: "oauth2.googleapis.com", path: "/revoke").map { formBody($0)["token"] }
}

private func googleStub(
    token: @escaping @Sendable (_ form: [String: String]) -> (Int, Data) = { _ in (200, tokenJSON) },
    revokeStatus: Int = 200,
    sub: String? = newAccountID,
    primaryDelay: Duration = .zero
) -> StubTransport {
    StubTransport { request in
        switch (request.url?.host, request.url?.path) {
        case ("oauth2.googleapis.com", "/token"):
            let (status, body) = token(formBody(request))
            return (status, ["Content-Type": "application/json"], body)
        case ("oauth2.googleapis.com", "/revoke"):
            return (revokeStatus, [:], Data())
        case ("oauth2.googleapis.com", "/tokeninfo"):
            return (200, [:], tokenInfo(sub: sub))
        case ("www.googleapis.com", "/calendar/v3/users/me/calendarList/primary") where primaryDelay > .zero:
            try await Task.sleep(for: primaryDelay)
            return (200, [:], json(#"{"id":"me@example.com","summary":"me@example.com","primary":true}"#))
        case ("www.googleapis.com", "/calendar/v3/users/me/calendarList/primary"):
            return (200, [:], json(#"{"id":"me@example.com","summary":"me@example.com","primary":true}"#))
        default:
            return (404, [:], Data())
        }
    }
}

private func signedInCredential(
    expiry: Date, refreshToken: String = "1//stored", email: String? = "me@example.com", accountID: String? = newAccountID
) -> StoredCredential {
    StoredCredential(accessToken: "ya29.stored", accessTokenExpiry: expiry, refreshToken: refreshToken,
                     grantedScopes: GoogleAuthConfiguration.defaultScopes, email: email, accountID: accountID,
                     clientID: testConfiguration.clientID, sessionID: "session-stored")
}

@MainActor
@Suite("GoogleAuth")
struct GoogleAuthTests {
    @Test("Sign-in exchanges the code with PKCE and stores tokens")
    func signIn() async throws {
        let transport = googleStub()
        let store = InMemoryCredentialStore()
        let agent = StubUserAgent()
        let clock = TestClock()
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: agent, now: { clock.now })
        #expect(!auth.isSignedIn)

        try await auth.signIn()

        #expect(auth.isSignedIn)
        #expect(auth.accountEmail == "me@example.com")
        #expect(!auth.isSigningIn)

        let tokenRequest = try #require(transport.requests(to: "oauth2.googleapis.com", path: "/token").first)
        #expect(tokenRequest.httpMethod == "POST")
        #expect(tokenRequest.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        let form = formBody(tokenRequest)
        #expect(form["grant_type"] == "authorization_code")
        #expect(form["code"] == "auth-code-123")
        #expect(form["client_id"] == "test-client.apps.googleusercontent.com")
        #expect(form["client_secret"] == "test-secret")
        #expect(form["redirect_uri"] == "http://127.0.0.1:49152/oauth2redirect")
        let authURL = try #require(agent.capturedURL.withLock { $0 })
        let verifier = try #require(form["code_verifier"])
        #expect(PKCE(verifier: verifier).challenge == queryItems(authURL)["code_challenge"])

        let stored = try #require(try store.loadCredential())
        #expect(stored.accessToken == "ya29.first")
        #expect(stored.refreshToken == "1//refresh-1")
        #expect(stored.email == "me@example.com")
        #expect(stored.accessTokenExpiry == clock.now.addingTimeInterval(3599))
        #expect(try await auth.accessToken(forceRefresh: false) == "ya29.first")
    }

    @Test("Omits client_secret when the configuration has none")
    func noSecret() async throws {
        let transport = googleStub()
        let auth = GoogleAuth(configuration: GoogleAuthConfiguration(clientID: "id"), store: InMemoryCredentialStore(),
                              transport: transport, userAgent: StubUserAgent())
        try await auth.signIn()
        let form = formBody(try #require(transport.requests(to: "oauth2.googleapis.com", path: "/token").first))
        #expect(form["client_secret"] == nil)
    }

    @Test("A redirect with the wrong state is rejected without exchanging the code")
    func stateMismatch() async throws {
        let transport = googleStub()
        let auth = GoogleAuth(configuration: testConfiguration, store: InMemoryCredentialStore(), transport: transport,
                              userAgent: StubUserAgent(overrideState: "forged"))
        await #expect(throws: GoogleCalendarError.stateMismatch) { try await auth.signIn() }
        #expect(transport.requests.isEmpty)
        #expect(!auth.isSignedIn)
    }

    @Test("User declining consent surfaces access_denied")
    func accessDenied() async throws {
        let auth = GoogleAuth(configuration: testConfiguration, store: InMemoryCredentialStore(), transport: googleStub(),
                              userAgent: StubUserAgent(code: nil, error: "access_denied"))
        await #expect(throws: GoogleCalendarError.authorizationFailed(error: "access_denied", description: nil)) {
            try await auth.signIn()
        }
    }

    @Test("Cancelling the browser step maps to signInCancelled")
    func cancelled() async throws {
        let auth = GoogleAuth(configuration: testConfiguration, store: InMemoryCredentialStore(), transport: googleStub(),
                              userAgent: CancellingUserAgent())
        await #expect(throws: GoogleCalendarError.signInCancelled) { try await auth.signIn() }
        #expect(!auth.isSigningIn)
    }

    @Test("Unchecked scopes on the consent screen are reported and the grant revoked")
    func missingScopes() async throws {
        let transport = googleStub(token: { _ in
            (200, json(#"{"access_token":"a","expires_in":3600,"refresh_token":"r","scope":"https://www.googleapis.com/auth/calendar.calendarlist.readonly"}"#))
        })
        let store = InMemoryCredentialStore()
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        await #expect(throws: GoogleCalendarError.missingScopes([GoogleAuthConfiguration.eventsReadOnlyScope])) {
            try await auth.signIn()
        }
        #expect(!auth.isSignedIn)
        #expect(try store.loadCredential() == nil)
        #expect(formBody(try #require(transport.requests(to: "oauth2.googleapis.com", path: "/revoke").first))["token"] == "r")
    }

    @Test("Token endpoint errors are typed")
    func tokenErrors() async throws {
        let transport = googleStub(token: { _ in (400, json(#"{"error":"invalid_client","error_description":"The OAuth client was not found."}"#)) })
        let auth = GoogleAuth(configuration: testConfiguration, store: InMemoryCredentialStore(), transport: transport, userAgent: StubUserAgent())
        await #expect(throws: GoogleCalendarError.oauth(error: "invalid_client", description: "The OAuth client was not found.")) {
            try await auth.signIn()
        }
    }

    @Test("Restores a stored session at init")
    func restoresSession() throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture))
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: googleStub(), userAgent: StubUserAgent())
        #expect(auth.isSignedIn)
        #expect(auth.accountEmail == "me@example.com")
    }

    @Test("Valid access tokens are returned without a network call")
    func validTokenNoRefresh() async throws {
        let clock = TestClock()
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: clock.now.addingTimeInterval(600)))
        let transport = googleStub()
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent(), now: { clock.now })
        #expect(try await auth.accessToken(forceRefresh: false) == "ya29.stored")
        #expect(transport.requests.isEmpty)
    }

    @Test("Expired access tokens are refreshed and the refresh token kept")
    func refresh() async throws {
        let clock = TestClock()
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: clock.now.addingTimeInterval(30)))
        let transport = googleStub(token: { _ in (200, json(#"{"access_token":"ya29.refreshed","expires_in":3600,"token_type":"Bearer"}"#)) })
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent(), now: { clock.now })

        #expect(try await auth.accessToken(forceRefresh: false) == "ya29.refreshed")

        let form = formBody(try #require(transport.requests(to: "oauth2.googleapis.com", path: "/token").first))
        #expect(form["grant_type"] == "refresh_token")
        #expect(form["refresh_token"] == "1//stored")
        #expect(form["client_id"] == "test-client.apps.googleusercontent.com")
        #expect(form["client_secret"] == "test-secret")
        let stored = try #require(try store.loadCredential())
        #expect(stored.accessToken == "ya29.refreshed")
        #expect(stored.refreshToken == "1//stored")
        #expect(stored.accessTokenExpiry == clock.now.addingTimeInterval(3600))
    }

    @Test("A rotated refresh token replaces the stored one")
    func rotatedRefreshToken() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantPast))
        let transport = googleStub(token: { _ in (200, json(#"{"access_token":"a2","expires_in":3600,"refresh_token":"1//rotated"}"#)) })
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        _ = try await auth.accessToken(forceRefresh: false)
        #expect(try store.loadCredential()?.refreshToken == "1//rotated")
    }

    @Test("forceRefresh refreshes even when the token looks valid")
    func forceRefresh() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture))
        let transport = googleStub(token: { _ in (200, json(#"{"access_token":"forced","expires_in":3600}"#)) })
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        #expect(try await auth.accessToken(forceRefresh: true) == "forced")
    }

    @Test("Concurrent callers share one refresh request")
    func coalescedRefresh() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantPast))
        let transport = StubTransport { request in
            try await Task.sleep(for: .milliseconds(50))
            return (200, [:], json(#"{"access_token":"shared","expires_in":3600}"#))
        }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        async let a = auth.accessToken(forceRefresh: false)
        async let b = auth.accessToken(forceRefresh: false)
        async let c = auth.accessToken(forceRefresh: false)
        let tokens = try await [a, b, c]
        #expect(tokens == ["shared", "shared", "shared"])
        #expect(transport.requests(to: "oauth2.googleapis.com", path: "/token").count == 1)
    }

    @Test("invalid_grant clears the session and asks for re-authentication")
    func invalidGrant() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantPast))
        let transport = googleStub(token: { _ in (400, json(#"{"error":"invalid_grant","error_description":"Token has been expired or revoked."}"#)) })
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        await #expect(throws: GoogleCalendarError.reauthenticationRequired) { try await auth.accessToken(forceRefresh: false) }
        #expect(!auth.isSignedIn)
        #expect(auth.accountEmail == nil)
        #expect(try store.loadCredential() == nil)
        await #expect(throws: GoogleCalendarError.notSignedIn) { try await auth.accessToken(forceRefresh: false) }
    }

    @Test("Refresh while offline throws offline and keeps the session")
    func refreshOffline() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantPast))
        let transport = StubTransport { _ in throw URLError(.notConnectedToInternet) }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        await #expect(throws: GoogleCalendarError.offline) { try await auth.accessToken(forceRefresh: false) }
        #expect(auth.isSignedIn)
        #expect(try store.loadCredential() != nil)
    }

    @Test("Sign-out revokes the refresh token and deletes it")
    func signOut() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture))
        let transport = googleStub()
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        try await auth.signOut()
        #expect(!auth.isSignedIn)
        #expect(auth.accountEmail == nil)
        #expect(try store.loadCredential() == nil)
        let revoke = try #require(transport.requests(to: "oauth2.googleapis.com", path: "/revoke").first)
        #expect(revoke.httpMethod == "POST")
        #expect(formBody(revoke)["token"] == "1//stored")
        await #expect(throws: GoogleCalendarError.notSignedIn) { try await auth.accessToken(forceRefresh: false) }
    }

    @Test("Sign-out still deletes local tokens when revocation fails offline")
    func signOutOffline() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture))
        let transport = StubTransport { _ in throw URLError(.notConnectedToInternet) }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        try await auth.signOut()
        #expect(!auth.isSignedIn)
        #expect(try store.loadCredential() == nil)
    }

    @Test("Signing in again replaces and revokes the previous account")
    func reSignIn() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, refreshToken: "1//old", email: "old@example.com", accountID: storedAccountID))
        let transport = googleStub()
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        try await auth.signIn()
        #expect(auth.accountEmail == "me@example.com")
        #expect(try store.loadCredential()?.refreshToken == "1//refresh-1")
        #expect(transport.requests(to: "oauth2.googleapis.com", path: "/revoke").map { formBody($0)["token"] } == ["1//old"])
    }

    @Test("Signing in again with the same account ID does not revoke the grant, even if the email changed")
    func reSignInSameAccount() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, refreshToken: "1//old", email: "renamed@example.com"))
        let transport = googleStub()
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        try await auth.signIn()
        #expect(try store.loadCredential()?.refreshToken == "1//refresh-1")
        #expect(transport.requests(to: "oauth2.googleapis.com", path: "/revoke").isEmpty)
    }

    @Test("Signing in again does not revoke when the previous account is unknown")
    func reSignInUnknownAccount() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, refreshToken: "1//old", email: "old@example.com", accountID: nil))
        let transport = googleStub()
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        try await auth.signIn()
        #expect(transport.requests(to: "oauth2.googleapis.com", path: "/revoke").isEmpty)
    }

    @Test("Signing out while the old account's grant is being revoked leaves the user signed out")
    func signOutDuringReplacement() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, refreshToken: "1//old", email: "old@example.com", accountID: storedAccountID))
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/token": return (200, [:], tokenJSON)
            case "/revoke":
                try? await Task.sleep(for: .milliseconds(300))
                return (200, [:], Data())
            default: return (200, [:], json(#"{"id":"me@example.com","sub":"100000000000000000001"}"#))
            }
        }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        let signIn = Task { try await auth.signIn() }
        while transport.requests(to: "oauth2.googleapis.com", path: "/revoke").isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try store.loadCredential()?.refreshToken == "1//refresh-1")
        try await auth.signOut()
        _ = try? await signIn.value
        #expect(!auth.isSignedIn)
        #expect(auth.accountEmail == nil)
        #expect(try store.loadCredential() == nil)
        #expect(transport.requests(to: "oauth2.googleapis.com", path: "/revoke").map { formBody($0)["token"] } == ["1//old", "1//refresh-1"])
    }

    @Test("Concurrent 401 retries all use the refreshed token while the email lookup is slow")
    func concurrentRefreshCommitsBeforeReturning() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, email: nil))
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/token":
                try await Task.sleep(for: .milliseconds(20))
                return (200, [:], json(#"{"access_token":"ya29.new","expires_in":3600}"#))
            case "/calendar/v3/users/me/calendarList/primary":
                try await Task.sleep(for: .milliseconds(150))
                return (200, [:], json(#"{"id":"me@example.com","sub":"100000000000000000001"}"#))
            default:
                let authorized = request.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.new"
                return authorized ? (200, [:], json(#"{"items":[]}"#)) : (401, [:], Data())
            }
        }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        let client = GoogleCalendarClient(auth: auth, transport: transport)
        async let a = client.calendars()
        async let b = client.calendars()
        let (first, second) = try await (a, b)
        #expect(first.isEmpty && second.isEmpty)
        #expect(transport.requests(to: "oauth2.googleapis.com", path: "/token").count == 1)
        await auth.identityBackfillFinished()
        #expect(auth.accountEmail == "me@example.com")
        #expect(try store.loadCredential()?.accessToken == "ya29.new")
    }

    @Test("Incomplete consent for the signed-in account keeps its grant and session")
    func incompleteConsentSameAccount() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture))
        let transport = googleStub(token: { _ in
            (200, json(#"{"access_token":"a","expires_in":3600,"refresh_token":"r","scope":"https://www.googleapis.com/auth/calendar.calendarlist.readonly"}"#))
        })
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        await #expect(throws: GoogleCalendarError.missingScopes([GoogleAuthConfiguration.eventsReadOnlyScope])) {
            try await auth.signIn()
        }
        #expect(transport.requests(to: "oauth2.googleapis.com", path: "/revoke").isEmpty)
        #expect(auth.isSignedIn)
        #expect(try store.loadCredential()?.refreshToken == "1//stored")
    }

    @Test("Incomplete consent for a different account revokes only the new grant")
    func incompleteConsentOtherAccount() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, refreshToken: "1//old", email: "old@example.com", accountID: storedAccountID))
        let transport = googleStub(token: { _ in
            (200, json(#"{"access_token":"a","expires_in":3600,"refresh_token":"r","scope":"https://www.googleapis.com/auth/calendar.calendarlist.readonly"}"#))
        })
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        await #expect(throws: GoogleCalendarError.missingScopes([GoogleAuthConfiguration.eventsReadOnlyScope])) {
            try await auth.signIn()
        }
        #expect(transport.requests(to: "oauth2.googleapis.com", path: "/revoke").map { formBody($0)["token"] } == ["r"])
        #expect(auth.isSignedIn)
        #expect(auth.accountEmail == "old@example.com")
    }

    @Test("Sign-in waits for a pending sign-out revocation before contacting Google")
    func signInWaitsForRevocation() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture))
        let events = Recorder<String>()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/revoke":
                events.append("revoke-start")
                try? await Task.sleep(for: .milliseconds(200))
                events.append("revoke-end")
                return (200, [:], Data())
            case "/token":
                events.append("token")
                return (200, [:], tokenJSON)
            default:
                return (200, [:], json(#"{"id":"me@example.com","sub":"100000000000000000001"}"#))
            }
        }
        let agent = StubUserAgent()
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: agent)
        let signOut = Task { try await auth.signOut() }
        while events.values.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!auth.isSignedIn)
        try await auth.signIn()
        try await signOut.value
        #expect(events.values == ["revoke-start", "revoke-end", "token"])
        #expect(auth.isSignedIn)
    }

    @Test("A failed Keychain write keeps the previous session and revokes only the new grant of another account")
    func replacementSaveFails() async throws {
        let store = FlakyStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, refreshToken: "1//old", email: "old@example.com", accountID: storedAccountID))
        let transport = googleStub()
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        store.failWrites = true
        await #expect(throws: GoogleCalendarError.keychain(errSecIO)) { try await auth.signIn() }
        #expect(auth.accountEmail == "old@example.com")
        #expect(revokedTokens(transport) == ["1//refresh-1"])
        #expect(try await auth.accessToken(forceRefresh: false) == "ya29.stored")
    }

    @Test("A failed Keychain write for the signed-in account keeps the shared grant")
    func replacementSaveFailsSameAccount() async throws {
        let store = FlakyStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, refreshToken: "1//old"))
        let transport = googleStub()
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        store.failWrites = true
        await #expect(throws: GoogleCalendarError.keychain(errSecIO)) { try await auth.signIn() }
        #expect(revokedTokens(transport).isEmpty)
        #expect(auth.isSignedIn)
    }

    @Test("A failed Keychain write with no active session revokes the new grant")
    func firstSignInSaveFails() async throws {
        let store = FlakyStore()
        store.failWrites = true
        let transport = googleStub()
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        await #expect(throws: GoogleCalendarError.keychain(errSecIO)) { try await auth.signIn() }
        #expect(revokedTokens(transport) == ["1//refresh-1"])
        #expect(!auth.isSignedIn)
    }

    @Test("Cancelling during the primary-calendar lookup revokes the new grant")
    func cancelDuringLookup() async throws {
        let transport = googleStub(primaryDelay: .seconds(5))
        let auth = GoogleAuth(configuration: testConfiguration, store: InMemoryCredentialStore(), transport: transport, userAgent: StubUserAgent())
        let signIn = Task { try await auth.signIn() }
        try await waitForRequest(transport, path: "/calendar/v3/users/me/calendarList/primary")
        signIn.cancel()
        await #expect(throws: GoogleCalendarError.signInCancelled) { try await signIn.value }
        #expect(revokedTokens(transport) == ["1//refresh-1"])
        #expect(!auth.isSignedIn)
    }

    @Test("Cancelling a sign-in of the signed-in account keeps the shared grant and session")
    func cancelDuringLookupSameAccount() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture))
        let transport = googleStub(primaryDelay: .seconds(5))
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        let signIn = Task { try await auth.signIn() }
        try await waitForRequest(transport, path: "/calendar/v3/users/me/calendarList/primary")
        signIn.cancel()
        await #expect(throws: GoogleCalendarError.signInCancelled) { try await signIn.value }
        #expect(revokedTokens(transport).isEmpty)
        #expect(auth.isSignedIn)
        #expect(try store.loadCredential()?.refreshToken == "1//stored")
    }

    @Test("Cancelling a sign-in of another account revokes only the new grant")
    func cancelDuringLookupOtherAccount() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, accountID: storedAccountID))
        let transport = googleStub(primaryDelay: .seconds(5))
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        let signIn = Task { try await auth.signIn() }
        try await waitForRequest(transport, path: "/calendar/v3/users/me/calendarList/primary")
        signIn.cancel()
        await #expect(throws: GoogleCalendarError.signInCancelled) { try await signIn.value }
        #expect(revokedTokens(transport) == ["1//refresh-1"])
        #expect(auth.isSignedIn)
    }

    @Test("Cancelling with an unknown account ID for the new grant does not revoke it")
    func cancelWithoutStableID() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, email: "old@example.com", accountID: storedAccountID))
        let transport = googleStub(sub: nil, primaryDelay: .seconds(5))
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        let signIn = Task { try await auth.signIn() }
        try await waitForRequest(transport, path: "/calendar/v3/users/me/calendarList/primary")
        signIn.cancel()
        await #expect(throws: GoogleCalendarError.signInCancelled) { try await signIn.value }
        #expect(revokedTokens(transport).isEmpty)
    }

    @Test("Signing out in the middle of a sign-in revokes both the old and the new grant")
    func signOutMidSignIn() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture))
        let transport = googleStub(primaryDelay: .seconds(5))
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        let signIn = Task { try await auth.signIn() }
        try await waitForRequest(transport, path: "/calendar/v3/users/me/calendarList/primary")
        try await auth.signOut()
        await #expect(throws: GoogleCalendarError.signInCancelled) { try await signIn.value }
        #expect(Set(revokedTokens(transport)) == ["1//stored", "1//refresh-1"])
        #expect(!auth.isSignedIn)
        #expect(try store.loadCredential() == nil)
    }

    @Test("Re-sign-in does not revoke the old grant when the new account has no stable ID")
    func reSignInWithoutStableID() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, refreshToken: "1//old", email: "old@example.com", accountID: storedAccountID))
        let transport = googleStub(sub: nil)
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        try await auth.signIn()
        #expect(auth.accountEmail == "me@example.com")
        #expect(revokedTokens(transport).isEmpty)
    }

    @Test("Sign-in stores the account's stable ID from tokeninfo")
    func storesAccountID() async throws {
        let store = InMemoryCredentialStore()
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: googleStub(), userAgent: StubUserAgent())
        try await auth.signIn()
        #expect(try store.loadCredential()?.accountID == newAccountID)
    }

    @Test("Switching accounts installs the new session before revoking the old one")
    func switchOrder() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, refreshToken: "1//old", email: "old@example.com", accountID: storedAccountID))
        let storedAtRevoke = Recorder<String?>()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/token": return (200, [:], tokenJSON)
            case "/revoke":
                storedAtRevoke.append(try? store.loadCredential()?.refreshToken)
                return (200, [:], Data())
            default: return (200, [:], json(#"{"id":"me@example.com","sub":"100000000000000000001"}"#))
            }
        }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        try await auth.signIn()
        #expect(storedAtRevoke.values == ["1//refresh-1"])
    }

    @Test("A stored credential for another client ID is not restored")
    func otherClientID() throws {
        let store = InMemoryCredentialStore()
        var credential = signedInCredential(expiry: .distantFuture)
        credential.clientID = "other.apps.googleusercontent.com"
        try store.saveCredential(credential)
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: googleStub(), userAgent: StubUserAgent())
        #expect(!auth.isSignedIn)
        #expect(try store.loadCredential() == nil)
    }

    @Test("A stored credential missing a required scope is not restored")
    func missingStoredScope() throws {
        let store = InMemoryCredentialStore()
        var credential = signedInCredential(expiry: .distantFuture)
        credential.grantedScopes = [GoogleAuthConfiguration.calendarListReadOnlyScope]
        try store.saveCredential(credential)
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: googleStub(), userAgent: StubUserAgent())
        #expect(!auth.isSignedIn)
    }

    @Test("A stored credential without a client ID (older format) is not restored")
    func legacyCredential() throws {
        let store = InMemoryCredentialStore()
        let legacy = #"{"accessToken":"a","accessTokenExpiry":0,"refreshToken":"r","grantedScopes":["https://www.googleapis.com/auth/calendar.events.readonly","https://www.googleapis.com/auth/calendar.calendarlist.readonly"]}"#
        try store.setData(json(legacy), forKey: StoredCredential.storageKey)
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: googleStub(), userAgent: StubUserAgent())
        #expect(!auth.isSignedIn)
    }

    @Test("Tokens are bound to their session; a new sign-in starts a new one")
    func sessionBinding() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, email: "old@example.com", accountID: storedAccountID))
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: googleStub(), userAgent: StubUserAgent())
        let first = try await auth.accessToken(forceRefresh: false, session: nil)
        #expect(first.sessionID == "session-stored")
        #expect(await auth.isCurrentSession("session-stored"))
        try await auth.signIn()
        #expect(!(await auth.isCurrentSession("session-stored")))
        await #expect(throws: GoogleCalendarError.sessionChanged) {
            try await auth.accessToken(forceRefresh: true, session: "session-stored")
        }
        let second = try await auth.accessToken(forceRefresh: false, session: nil)
        #expect(second.sessionID != first.sessionID)
        let refreshed = try await auth.accessToken(forceRefresh: true, session: second.sessionID)
        #expect(refreshed.sessionID == second.sessionID)
    }
}

private func tokenJSONWithIDToken(sub: String) -> Data {
    json(#"{"access_token":"ya29.first","expires_in":3599,"refresh_token":"1//refresh-1","scope":"openid https://www.googleapis.com/auth/calendar.calendarlist.readonly https://www.googleapis.com/auth/calendar.events.readonly","id_token":"\#(idToken(sub: sub))"}"#)
}

@MainActor
@Suite("GoogleAuth account identity")
struct GoogleAuthIdentityTests {
    @Test("The account ID comes from the ID token without a tokeninfo request")
    func idTokenSubject() async throws {
        let store = InMemoryCredentialStore()
        let transport = googleStub(token: { _ in (200, tokenJSONWithIDToken(sub: "42")) }, sub: nil)
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        try await auth.signIn()
        #expect(try store.loadCredential()?.accountID == "42")
        #expect(transport.requests(to: "oauth2.googleapis.com", path: "/tokeninfo").isEmpty)
    }

    @Test("An ID token for another client or issuer is ignored", arguments: [
        idToken(sub: "42", audience: "other.apps.googleusercontent.com"),
        idToken(sub: "42", issuer: "https://evil.example.com"),
        "not-a-jwt",
    ])
    func foreignIDToken(token: String) {
        let response = TokenResponse(accessToken: "a", expiresIn: 1, refreshToken: nil, scope: nil, tokenType: nil, idToken: token)
        #expect(response.subject(audience: testConfiguration.clientID) == nil)
    }

    @Test("An ID token whose audience is a list containing the client is accepted")
    func audienceList() throws {
        let payload = Data(#"{"iss":"accounts.google.com","aud":["x","test-client.apps.googleusercontent.com"],"sub":"7"}"#.utf8)
            .base64EncodedString().replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        let response = TokenResponse(accessToken: "a", expiresIn: 1, refreshToken: nil, scope: nil, tokenType: nil, idToken: "e30.\(payload).c2ln")
        #expect(response.subject(audience: testConfiguration.clientID) == "7")
    }

    @Test("tokeninfo is called with the access token in the Authorization header, never in the URL or body")
    func tokenInfoUsesHeader() async throws {
        let transport = googleStub()
        let auth = GoogleAuth(configuration: testConfiguration, store: InMemoryCredentialStore(), transport: transport, userAgent: StubUserAgent())
        try await auth.signIn()
        let request = try #require(transport.requests(to: "oauth2.googleapis.com", path: "/tokeninfo").first)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.first")
        #expect(request.url?.query == nil)
        #expect(request.httpBody == nil)
        for sent in transport.requests {
            #expect(sent.url?.absoluteString.contains("ya29") == false)
        }
    }

    @Test("Cleanup after a cancelled sign-in reuses the account ID it already has")
    func abandonReusesKnownID() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, accountID: storedAccountID))
        let tokenInfoCalls = Recorder<Int>()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/token": return (200, [:], tokenJSON)
            case "/tokeninfo":
                return tokenInfoCalls.record(1) == 1 ? (200, [:], tokenInfo(sub: newAccountID)) : (500, [:], Data())
            case "/revoke": return (200, [:], Data())
            default:
                try await Task.sleep(for: .seconds(5))
                return (200, [:], json(#"{"id":"me@example.com"}"#))
            }
        }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        let signIn = Task { try await auth.signIn() }
        try await waitForRequest(transport, path: "/calendar/v3/users/me/calendarList/primary")
        signIn.cancel()
        await #expect(throws: GoogleCalendarError.signInCancelled) { try await signIn.value }
        #expect(tokenInfoCalls.values.count == 1)
        #expect(revokedTokens(transport) == ["1//refresh-1"])
        #expect(auth.isSignedIn)
    }

    @Test("A stored credential without an account ID is upgraded through tokeninfo and revoked when it is another account")
    func legacyCredentialUpgrade() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, refreshToken: "1//old", email: "old@example.com", accountID: nil))
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/token": return (200, [:], tokenJSONWithIDToken(sub: newAccountID))
            case "/tokeninfo":
                let bearer = request.value(forHTTPHeaderField: "Authorization")
                return (200, [:], tokenInfo(sub: bearer == "Bearer ya29.stored" ? storedAccountID : newAccountID))
            case "/revoke": return (200, [:], Data())
            default: return (200, [:], json(#"{"id":"me@example.com"}"#))
            }
        }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        try await auth.signIn()
        #expect(revokedTokens(transport) == ["1//old"])
        #expect(try store.loadCredential()?.accountID == newAccountID)
    }

    @Test("A legacy credential with an expired access token is upgraded through a refresh")
    func legacyCredentialUpgradeByRefresh() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantPast, refreshToken: "1//old", email: "old@example.com", accountID: nil))
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/token":
                if formBody(request)["grant_type"] == "refresh_token" {
                    return (200, [:], json(#"{"access_token":"ya29.oldfresh","expires_in":3600,"id_token":"\#(idToken(sub: storedAccountID))"}"#))
                }
                return (200, [:], tokenJSONWithIDToken(sub: newAccountID))
            case "/tokeninfo": return (401, [:], Data())
            case "/revoke": return (200, [:], Data())
            default: return (200, [:], json(#"{"id":"me@example.com"}"#))
            }
        }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        try await auth.signIn()
        #expect(revokedTokens(transport) == ["1//old"])
    }

    @Test("A legacy credential whose account cannot be identified is not revoked")
    func legacyCredentialUnknown() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, refreshToken: "1//old", email: "old@example.com", accountID: nil))
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/token":
                if formBody(request)["grant_type"] == "refresh_token" {
                    return (200, [:], json(#"{"access_token":"ya29.oldfresh","expires_in":3600}"#))
                }
                return (200, [:], tokenJSONWithIDToken(sub: newAccountID))
            case "/tokeninfo": return (200, [:], tokenInfo(sub: nil))
            case "/revoke": return (200, [:], Data())
            default: return (200, [:], json(#"{"id":"me@example.com"}"#))
            }
        }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        try await auth.signIn()
        #expect(revokedTokens(transport).isEmpty)
    }
}

@MainActor
@Suite("GoogleAuth identity backfill and grant cleanup")
struct GoogleAuthBackfillTests {
    private func identityGatedStub(_ gate: Gate) -> StubTransport {
        StubTransport { request in
            switch request.url?.path {
            case "/token": return (200, [:], json(#"{"access_token":"ya29.new","expires_in":3600}"#))
            case "/tokeninfo":
                try await gate.wait()
                return (200, [:], tokenInfo(sub: newAccountID))
            case "/calendar/v3/users/me/calendarList/primary":
                try await gate.wait()
                return (200, [:], json(#"{"id":"me@example.com"}"#))
            default: return (404, [:], Data())
            }
        }
    }

    @Test("A refresh commits and returns the new token before the identity lookup finishes, then backfills it")
    func refreshReturnsBeforeIdentityLookup() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantPast, email: nil, accountID: nil))
        let gate = Gate()
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: identityGatedStub(gate), userAgent: StubUserAgent())

        #expect(try await auth.accessToken(forceRefresh: false) == "ya29.new")
        let committed = try #require(try store.loadCredential())
        #expect(committed.accessToken == "ya29.new")
        #expect(committed.accountID == nil)

        gate.open()
        await auth.identityBackfillFinished()
        let backfilled = try #require(try store.loadCredential())
        #expect(backfilled.accountID == newAccountID)
        #expect(backfilled.email == "me@example.com")
        #expect(backfilled.accessToken == "ya29.new")
        #expect(backfilled.sessionID == "session-stored")
        #expect(auth.accountEmail == "me@example.com")
    }

    @Test("The identity backfill gives up after its timeout and leaves the session untouched")
    func identityBackfillIsBounded() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantPast, email: nil, accountID: nil))
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: identityGatedStub(Gate()), userAgent: StubUserAgent())
        auth.identityLookupTimeout = .milliseconds(50)

        #expect(try await auth.accessToken(forceRefresh: false) == "ya29.new")
        await auth.identityBackfillFinished()
        let stored = try #require(try store.loadCredential())
        #expect(stored.accountID == nil)
        #expect(stored.accessToken == "ya29.new")
        #expect(auth.isSignedIn)
    }

    @Test("An identity backfill that finishes after sign-out does not restore the session")
    func identityBackfillOnlyUpdatesSameSession() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantPast, email: nil, accountID: nil))
        let gate = Gate()
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: identityGatedStub(gate), userAgent: StubUserAgent())

        _ = try await auth.accessToken(forceRefresh: false)
        try await auth.signOut()
        gate.open()
        await auth.identityBackfillFinished()
        #expect(try store.loadCredential() == nil)
        #expect(!auth.isSignedIn)
        #expect(auth.accountEmail == nil)
    }

    @Test("Identifying a legacy active session through a refresh keeps the rotated refresh token")
    func legacyActiveLookupKeepsRotatedToken() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, accountID: nil))
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/token":
                if formBody(request)["grant_type"] == "refresh_token" {
                    #expect(formBody(request)["refresh_token"] == "1//stored")
                    return (200, [:], json(#"{"access_token":"ya29.rotated","expires_in":3600,"refresh_token":"1//rotated","id_token":"\#(idToken(sub: newAccountID))"}"#))
                }
                return (200, [:], json(#"{"access_token":"a","expires_in":3600,"refresh_token":"r","scope":"https://www.googleapis.com/auth/calendar.calendarlist.readonly","id_token":"\#(idToken(sub: newAccountID))"}"#))
            case "/tokeninfo": return (401, [:], Data())
            case "/revoke": return (200, [:], Data())
            default: return (200, [:], json(#"{"id":"me@example.com"}"#))
            }
        }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        await #expect(throws: GoogleCalendarError.missingScopes([GoogleAuthConfiguration.eventsReadOnlyScope])) {
            try await auth.signIn()
        }
        #expect(revokedTokens(transport).isEmpty)
        #expect(auth.isSignedIn)
        let stored = try #require(try store.loadCredential())
        #expect(stored.refreshToken == "1//rotated")
        #expect(stored.sessionID == "session-stored")
        #expect(stored.accountID == newAccountID)
        #expect(try await auth.accessToken() == "ya29.rotated")
    }

    @Test("Signing out during an account switch still identifies and revokes the replaced grant")
    func signOutDuringOldGrantLookup() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, refreshToken: "1//old", email: "old@example.com", accountID: nil))
        let gate = Gate()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/token": return (200, [:], tokenJSONWithIDToken(sub: newAccountID))
            case "/tokeninfo":
                try await gate.wait()
                return (200, [:], tokenInfo(sub: storedAccountID))
            case "/revoke": return (200, [:], Data())
            default: return (200, [:], json(#"{"id":"me@example.com"}"#))
            }
        }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        let signIn = Task { try await auth.signIn() }
        try await waitForRequest(transport, path: "/tokeninfo")
        try await auth.signOut()
        gate.open()
        _ = try? await signIn.value
        #expect(Set(revokedTokens(transport)) == ["1//refresh-1", "1//old"])
        #expect(!auth.isSignedIn)
        #expect(try store.loadCredential() == nil)
    }
}

@MainActor
@Suite("GoogleAuth abandoned-grant cleanup and identity merging")
struct GoogleAuthAbandonTests {
    nonisolated private static let partialGrant = #"{"access_token":"ya29.partial","expires_in":3600,"refresh_token":"r","scope":"https://www.googleapis.com/auth/calendar.calendarlist.readonly"}"#

    private func refreshRequests(_ transport: StubTransport) -> [URLRequest] {
        transport.requests(to: "oauth2.googleapis.com", path: "/token").filter { formBody($0)["grant_type"] == "refresh_token" }
    }

    @Test("Signing out while cleanup identifies the legacy session revokes the abandoned grant")
    func signOutDuringAbandonLookup() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, accountID: nil))
        let gate = Gate()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/token":
                if formBody(request)["grant_type"] == "refresh_token" {
                    try await gate.wait()
                    return (200, [:], json(#"{"access_token":"ya29.late","expires_in":3600}"#))
                }
                return (200, [:], json(Self.partialGrant))
            case "/tokeninfo":
                let bearer = request.value(forHTTPHeaderField: "Authorization")
                return bearer == "Bearer ya29.partial" ? (200, [:], tokenInfo(sub: newAccountID)) : (401, [:], Data())
            case "/revoke": return (200, [:], Data())
            default: return (200, [:], json(#"{"id":"me@example.com"}"#))
            }
        }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        let signIn = Task { try await auth.signIn() }
        while refreshRequests(transport).isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try await auth.signOut()
        gate.open()
        _ = try? await signIn.value
        #expect(Set(revokedTokens(transport)) == ["1//stored", "r"])
        #expect(!auth.isSignedIn)
        #expect(try store.loadCredential() == nil)
    }

    @Test("Cleanup revokes another account's grant once tokeninfo answers, even while the email lookup hangs")
    func accountIDBackfillDoesNotWaitForEmail() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, email: nil, accountID: nil))
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/token":
                if formBody(request)["grant_type"] == "refresh_token" {
                    return (200, [:], json(#"{"access_token":"ya29.fresh","expires_in":3600}"#))
                }
                return (200, [:], json(Self.partialGrant))
            case "/tokeninfo":
                switch request.value(forHTTPHeaderField: "Authorization") {
                case "Bearer ya29.partial": return (200, [:], tokenInfo(sub: newAccountID))
                case "Bearer ya29.fresh": return (200, [:], tokenInfo(sub: storedAccountID))
                default: return (401, [:], Data())
                }
            case "/revoke": return (200, [:], Data())
            case "/calendar/v3/users/me/calendarList/primary"
                where request.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.fresh":
                try await Task.sleep(for: .seconds(60))
                return (200, [:], json(#"{"id":"old@example.com"}"#))
            default: return (200, [:], json(#"{"id":"me@example.com"}"#))
            }
        }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        auth.identityLookupTimeout = .milliseconds(300)
        await #expect(throws: GoogleCalendarError.missingScopes([GoogleAuthConfiguration.eventsReadOnlyScope])) {
            try await auth.signIn()
        }
        #expect(revokedTokens(transport) == ["r"])
        await auth.identityBackfillFinished()
        let stored = try #require(try store.loadCredential())
        #expect(stored.accountID == storedAccountID)
        #expect(stored.email == nil)
        #expect(stored.accessToken == "ya29.fresh")
    }

    @Test("Cleanup of a grant without a known account ID does not refresh the signed-in session")
    func unknownAbandonedGrantSkipsActiveLookup() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantFuture, accountID: nil))
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/token":
                if formBody(request)["grant_type"] == "refresh_token" {
                    return (400, [:], json(#"{"error":"invalid_grant"}"#))
                }
                return (200, [:], json(Self.partialGrant))
            case "/tokeninfo": return (200, [:], tokenInfo(sub: nil))
            case "/revoke": return (200, [:], Data())
            default: return (200, [:], json(#"{"id":"me@example.com"}"#))
            }
        }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        await #expect(throws: GoogleCalendarError.missingScopes([GoogleAuthConfiguration.eventsReadOnlyScope])) {
            try await auth.signIn()
        }
        #expect(refreshRequests(transport).isEmpty)
        #expect(revokedTokens(transport).isEmpty)
        #expect(auth.isSignedIn)
        #expect(try store.loadCredential()?.refreshToken == "1//stored")
    }

    @Test("A refresh that overlaps the previous identity backfill keeps the backfilled email and account ID")
    func secondRefreshKeepsBackfilledIdentity() async throws {
        let store = InMemoryCredentialStore()
        try store.saveCredential(signedInCredential(expiry: .distantPast, email: nil, accountID: nil))
        let gate = Gate()
        let refreshes = Recorder<Int>()
        let transport = StubTransport { request in
            let firstToken = request.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.one"
            switch request.url?.path {
            case "/token":
                if refreshes.record(1) == 1 { return (200, [:], json(#"{"access_token":"ya29.one","expires_in":3600}"#)) }
                try await gate.wait()
                return (200, [:], json(#"{"access_token":"ya29.two","expires_in":3600}"#))
            case "/tokeninfo":
                return firstToken ? (200, [:], tokenInfo(sub: newAccountID)) : (401, [:], Data())
            case "/calendar/v3/users/me/calendarList/primary":
                return firstToken ? (200, [:], json(#"{"id":"me@example.com"}"#)) : (401, [:], Data())
            default: return (404, [:], Data())
            }
        }
        let auth = GoogleAuth(configuration: testConfiguration, store: store, transport: transport, userAgent: StubUserAgent())
        #expect(try await auth.accessToken() == "ya29.one")
        let second = Task { try await auth.accessToken(forceRefresh: true) }
        while refreshes.values.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        await auth.identityBackfillFinished()
        gate.open()
        #expect(try await second.value == "ya29.two")
        await auth.identityBackfillFinished()
        let stored = try #require(try store.loadCredential())
        #expect(stored.accessToken == "ya29.two")
        #expect(stored.accountID == newAccountID)
        #expect(stored.email == "me@example.com")
        #expect(auth.accountEmail == "me@example.com")
    }
}

private final class Gate: Sendable {
    private let isOpen = Mutex(false)
    func open() { isOpen.withLock { $0 = true } }
    func wait() async throws {
        while !isOpen.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private func waitForRequest(_ transport: StubTransport, path: String) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while transport.requests.allSatisfy({ $0.url?.path != path }) {
        guard ContinuousClock.now < deadline else { throw CancellationError() }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private final class FlakyStore: CredentialStore {
    private let inner = InMemoryCredentialStore()
    private let failing = Mutex(false)
    var failWrites: Bool {
        get { failing.withLock { $0 } }
        set { failing.withLock { $0 = newValue } }
    }

    func data(forKey key: String) throws -> Data? { try inner.data(forKey: key) }
    func setData(_ data: Data, forKey key: String) throws {
        if failWrites { throw GoogleCalendarError.keychain(errSecIO) }
        try inner.setData(data, forKey: key)
    }
    func removeData(forKey key: String) throws { try inner.removeData(forKey: key) }
}
