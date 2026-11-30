import Foundation
import Testing
@testable import GoogleCalendarKit

@Suite("Loopback redirect")
struct LoopbackTests {
    private static func browser(appending query: String, probeOtherPathFirst: Bool = false) -> LoopbackAuthorizationUserAgent.Opener {
        { authURL in
            guard let redirect = queryItems(authURL)["redirect_uri"] else { return false }
            Task {
                if probeOtherPathFirst {
                    let favicon = URL(string: redirect)!.deletingLastPathComponent().appending(path: "favicon.ico")
                    _ = try? await URLSession.shared.data(from: favicon)
                }
                _ = try? await URLSession.shared.data(from: URL(string: redirect + "?" + query)!)
            }
            return true
        }
    }

    @Test("Receives the redirect on a random loopback port")
    func receivesRedirect() async throws {
        let agent = LoopbackAuthorizationUserAgent(timeout: .seconds(10), open: Self.browser(appending: "state=abc&code=4%2F0xyz", probeOtherPathFirst: true))
        let redirect = try await agent.authorize(configuration: testConfiguration, expectedState: "abc") { redirectURI in
            #expect(redirectURI.host == "127.0.0.1")
            #expect(redirectURI.path == "/oauth2redirect")
            #expect((redirectURI.port ?? 0) > 0)
            return AuthorizationRequest(configuration: testConfiguration, redirectURI: redirectURI, state: "abc").url
        }
        #expect(redirect.path == "/oauth2redirect")
        #expect(queryItems(redirect)["code"] == "4/0xyz")
        #expect(queryItems(redirect)["state"] == "abc")
    }

    @Test("Times out as signInCancelled when the browser never returns")
    func timeout() async throws {
        let agent = LoopbackAuthorizationUserAgent(timeout: .milliseconds(200), open: { _ in true })
        await #expect(throws: GoogleCalendarError.signInCancelled) {
            _ = try await agent.authorize(configuration: testConfiguration, expectedState: "s") { $0 }
        }
    }

    @Test("Reports when the browser cannot be opened")
    func browserUnavailable() async throws {
        let agent = LoopbackAuthorizationUserAgent(timeout: .seconds(5), open: { _ in false })
        await #expect(throws: GoogleCalendarError.browserUnavailable) {
            _ = try await agent.authorize(configuration: testConfiguration, expectedState: "s") { $0 }
        }
    }

    @Test("Full sign-in through the loopback listener with a stubbed token endpoint")
    @MainActor
    func endToEnd() async throws {
        let transport = StubTransport { request in
            if request.url?.path == "/token" {
                return (200, [:], json(#"{"access_token":"a","expires_in":3600,"refresh_token":"r","scope":"https://www.googleapis.com/auth/calendar.events.readonly https://www.googleapis.com/auth/calendar.calendarlist.readonly"}"#))
            }
            return (200, [:], json(#"{"id":"me@example.com"}"#))
        }
        let opener: LoopbackAuthorizationUserAgent.Opener = { authURL in
            let query = queryItems(authURL)
            guard let redirect = query["redirect_uri"], let state = query["state"] else { return false }
            Task { _ = try? await URLSession.shared.data(from: URL(string: "\(redirect)?state=\(state)&code=c0de")!) }
            return true
        }
        let auth = GoogleAuth(configuration: testConfiguration, store: InMemoryCredentialStore(), transport: transport,
                              userAgent: LoopbackAuthorizationUserAgent(timeout: .seconds(10), open: opener))
        try await auth.signIn()
        #expect(auth.isSignedIn)
        #expect(auth.accountEmail == "me@example.com")
        let form = formBody(try #require(transport.requests.first { $0.url?.path == "/token" }))
        #expect(form["code"] == "c0de")
        #expect(form["redirect_uri"]?.hasPrefix("http://127.0.0.1:") == true)
    }

    @Test("start() after stop() fails instead of waiting forever", .timeLimit(.minutes(1)))
    func startAfterStop() async throws {
        let server = try LoopbackRedirectServer(host: "127.0.0.1", port: nil, path: "/oauth2redirect", expectedState: "s")
        server.stop()
        await #expect(throws: CancellationError.self) { _ = try await server.start() }
    }

    @Test("Listens on IPv6 loopback")
    func ipv6() async throws {
        let configuration = GoogleAuthConfiguration(clientID: "id", redirectHost: "::1")
        let agent = LoopbackAuthorizationUserAgent(timeout: .seconds(10), open: Self.browser(appending: "state=s&code=c"))
        let redirect = try await agent.authorize(configuration: configuration, expectedState: "s") { redirectURI in
            #expect(redirectURI.absoluteString.hasPrefix("http://[::1]:"))
            return AuthorizationRequest(configuration: configuration, redirectURI: redirectURI, state: "s").url
        }
        #expect(queryItems(redirect)["code"] == "c")
    }

    @Test("The browser page does not claim the sign-in succeeded")
    func neutralPage() {
        #expect(!LoopbackRedirectServer.page(succeeded: true).localizedCaseInsensitiveContains("signed in"))
        #expect(LoopbackRedirectServer.page(succeeded: true).contains("Return to the app"))
    }

    @Test("A stale callback with another state is answered with 400 and the listener keeps waiting")
    func staleCallbackIgnored() async throws {
        let staleStatus = Recorder<Int>()
        let opener: LoopbackAuthorizationUserAgent.Opener = { authURL in
            guard let redirect = queryItems(authURL)["redirect_uri"] else { return false }
            Task {
                let stale = try? await URLSession.shared.data(from: URL(string: redirect + "?state=old&code=stale")!)
                staleStatus.append((stale?.1 as? HTTPURLResponse)?.statusCode ?? 0)
                _ = try? await URLSession.shared.data(from: URL(string: redirect + "?state=current&code=fresh")!)
            }
            return true
        }
        let agent = LoopbackAuthorizationUserAgent(timeout: .seconds(10), open: opener)
        let redirect = try await agent.authorize(configuration: testConfiguration, expectedState: "current") { redirectURI in
            AuthorizationRequest(configuration: testConfiguration, redirectURI: redirectURI, state: "current").url
        }
        #expect(queryItems(redirect)["code"] == "fresh")
        #expect(staleStatus.values == [400])
    }

    @Test("Callback paths keep their trailing slash")
    func trailingSlash() {
        #expect(LoopbackRedirectServer.path(of: URL(string: "http://127.0.0.1:1/oauth2redirect/?code=c")!) == "/oauth2redirect/")
        #expect(LoopbackRedirectServer.path(of: URL(string: "http://127.0.0.1:1/oauth2redirect?code=c")!) == "/oauth2redirect")
    }

    @Test("A redirect path with a trailing slash only accepts callbacks with that slash")
    func trailingSlashListener() async throws {
        let configuration = GoogleAuthConfiguration(clientID: "id", redirectPath: "/cb/")
        let wrongPathStatus = Recorder<Int>()
        let opener: LoopbackAuthorizationUserAgent.Opener = { authURL in
            guard let redirect = queryItems(authURL)["redirect_uri"] else { return false }
            Task {
                let withoutSlash = String(redirect.dropLast())
                let wrong = try? await URLSession.shared.data(from: URL(string: withoutSlash + "?state=s&code=wrong")!)
                wrongPathStatus.append((wrong?.1 as? HTTPURLResponse)?.statusCode ?? 0)
                _ = try? await URLSession.shared.data(from: URL(string: redirect + "?state=s&code=right")!)
            }
            return true
        }
        let agent = LoopbackAuthorizationUserAgent(timeout: .seconds(10), open: opener)
        let redirect = try await agent.authorize(configuration: configuration, expectedState: "s") { redirectURI in
            #expect(redirectURI.absoluteString.hasSuffix("/cb/"))
            return AuthorizationRequest(configuration: configuration, redirectURI: redirectURI, state: "s").url
        }
        #expect(queryItems(redirect)["code"] == "right")
        #expect(wrongPathStatus.values == [404])
    }

    @Test("A non-ASCII redirect path is matched in its percent-encoded form")
    func encodedPath() async throws {
        let configuration = GoogleAuthConfiguration(clientID: "id", redirectPath: "/café/")
        let agent = LoopbackAuthorizationUserAgent(timeout: .seconds(10), open: Self.browser(appending: "state=s&code=c"))
        let redirect = try await agent.authorize(configuration: configuration, expectedState: "s") { redirectURI in
            #expect(redirectURI.absoluteString.hasSuffix("/caf%C3%A9/"))
            return AuthorizationRequest(configuration: configuration, redirectURI: redirectURI, state: "s").url
        }
        #expect(queryItems(redirect)["code"] == "c")
    }
}
