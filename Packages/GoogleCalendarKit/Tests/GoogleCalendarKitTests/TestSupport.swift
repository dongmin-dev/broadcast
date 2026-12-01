import Foundation
import Synchronization
import Testing
@testable import GoogleCalendarKit

final class StubTransport: HTTPTransport {
    typealias Handler = @Sendable (URLRequest) async throws -> (Int, [String: String], Data)

    private let handler: Handler
    private let recorded = Mutex<[URLRequest]>([])

    init(_ handler: @escaping Handler) {
        self.handler = handler
    }

    var requests: [URLRequest] { recorded.withLock { $0 } }

    func requests(to host: String, path: String? = nil) -> [URLRequest] {
        requests.filter { $0.url?.host == host && (path == nil || $0.url?.path == path) }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        recorded.withLock { $0.append(request) }
        let (status, headers, body) = try await handler(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        return (body, response)
    }
}

final class StubUserAgent: AuthorizationUserAgent {
    let redirectURI = URL(string: "http://127.0.0.1:49152/oauth2redirect")!
    let code: String?
    let error: String?
    let overrideState: String?
    let capturedURL = Mutex<URL?>(nil)

    init(code: String? = "auth-code-123", error: String? = nil, overrideState: String? = nil) {
        self.code = code
        self.error = error
        self.overrideState = overrideState
    }

    func authorize(configuration: GoogleAuthConfiguration, expectedState: String, makeAuthorizationURL: @Sendable (URL) -> URL) async throws -> URL {
        let url = makeAuthorizationURL(redirectURI)
        #expect(queryItems(url)["state"] == expectedState)
        capturedURL.withLock { $0 = url }
        let state = overrideState ?? queryItems(url)["state"] ?? ""
        var pairs = [("state", state)]
        if let code { pairs.append(("code", code)) }
        if let error { pairs.append(("error", error)) }
        return URL(string: redirectURI.absoluteString + "?" + FormEncoding.encode(pairs))!
    }
}

final class CancellingUserAgent: AuthorizationUserAgent {
    func authorize(configuration: GoogleAuthConfiguration, expectedState: String, makeAuthorizationURL: @Sendable (URL) -> URL) async throws -> URL {
        throw CancellationError()
    }
}

func queryItems(_ url: URL) -> [String: String] {
    FormEncoding.decode(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? "")
}

func formBody(_ request: URLRequest) -> [String: String] {
    FormEncoding.decode(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
}

func json(_ string: String) -> Data { Data(string.utf8) }

func utc(_ iso8601: String) -> Date {
    try! Date(iso8601, strategy: .iso8601)
}

final class TestClock: Sendable {
    private let current: Mutex<Date>
    init(_ date: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = Mutex(date) }
    var now: Date { current.withLock { $0 } }
    func advance(by seconds: TimeInterval) { current.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

let testConfiguration = GoogleAuthConfiguration(clientID: "test-client.apps.googleusercontent.com", clientSecret: "test-secret")

final class StubTokens: AccessTokenProvider {
    private let state = Mutex<(token: Int, forced: Int, session: Int)>((1, 0, 1))
    var forcedRefreshes: Int { state.withLock { $0.forced } }

    func switchSession() { state.withLock { $0.session += 1 } }
    func refreshElsewhere() { state.withLock { $0.token += 1 } }

    func accessToken(forceRefresh: Bool, session: String?) async throws -> AccessToken {
        try state.withLock { state in
            let current = "s\(state.session)"
            if let session, session != current { throw GoogleCalendarError.sessionChanged }
            if forceRefresh { state.token += 1; state.forced += 1 }
            return AccessToken(value: "token-\(state.token)", sessionID: current)
        }
    }

    func isCurrentSession(_ sessionID: String) async -> Bool {
        state.withLock { "s\($0.session)" == sessionID }
    }
}

final class Recorder<Value: Sendable>: Sendable {
    private let storage = Mutex<[Value]>([])
    func append(_ value: Value) { storage.withLock { $0.append(value) } }
    var values: [Value] { storage.withLock { $0 } }
    func record(_ value: Value) -> Int { storage.withLock { $0.append(value); return $0.count } }
}

func idToken(sub: String, audience: String = testConfiguration.clientID, issuer: String = "https://accounts.google.com") -> String {
    func segment(_ object: String) -> String {
        Data(object.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    return segment(#"{"alg":"RS256","kid":"k"}"#) + "." + segment(#"{"iss":"\#(issuer)","aud":"\#(audience)","sub":"\#(sub)"}"#) + ".c2ln"
}
