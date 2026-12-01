import Foundation

struct AuthorizationRequest: Sendable {
    let configuration: GoogleAuthConfiguration
    let redirectURI: URL
    let pkce: PKCE
    let state: String

    init(configuration: GoogleAuthConfiguration, redirectURI: URL, pkce: PKCE = .generate(), state: String = makeOAuthState()) {
        self.configuration = configuration
        self.redirectURI = redirectURI
        self.pkce = pkce
        self.state = state
    }

    var url: URL {
        var items: [(String, String)] = [
            ("client_id", configuration.clientID),
            ("redirect_uri", redirectURI.absoluteString),
            ("response_type", "code"),
            ("scope", configuration.requestedScopes.joined(separator: " ")),
            ("code_challenge", pkce.challenge),
            ("code_challenge_method", pkce.method),
            ("state", state),
            // Google returns a refresh token on a repeat sign-in only when consent is shown again.
            ("access_type", "offline"),
            ("prompt", "consent"),
        ]
        if let hint = configuration.loginHint { items.append(("login_hint", hint)) }
        var components = URLComponents(url: GoogleEndpoints.authorization, resolvingAgainstBaseURL: false)!
        components.percentEncodedQuery = FormEncoding.encode(items)
        return components.url!
    }

    func authorizationCode(from redirect: URL) throws -> String {
        let query = FormEncoding.decode(URLComponents(url: redirect, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? "")
        guard query["state"] == state else { throw GoogleCalendarError.stateMismatch }
        if let error = query["error"] {
            throw GoogleCalendarError.authorizationFailed(error: error, description: query["error_description"])
        }
        guard let code = query["code"], !code.isEmpty else { throw GoogleCalendarError.missingAuthorizationCode }
        return code
    }
}

struct TokenResponse: Decodable, Sendable {
    let accessToken: String
    let expiresIn: TimeInterval
    let refreshToken: String?
    let scope: String?
    let tokenType: String?
    let idToken: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
        case scope
        case tokenType = "token_type"
        case idToken = "id_token"
    }

    init(accessToken: String, expiresIn: TimeInterval, refreshToken: String?, scope: String?, tokenType: String?, idToken: String? = nil) {
        self.accessToken = accessToken
        self.expiresIn = expiresIn
        self.refreshToken = refreshToken
        self.scope = scope
        self.tokenType = tokenType
        self.idToken = idToken
    }

    func subject(audience: String) -> String? {
        idToken.flatMap { IDTokenClaims(jwt: $0) }.flatMap { $0.subject(audience: audience) }
    }

    var scopes: [String]? {
        scope.map { $0.split(separator: " ").map(String.init) }
    }
}

// The ID token comes straight from Google's token endpoint over TLS, so OpenID Connect does not require checking its signature.
struct IDTokenClaims: Decodable {
    enum Audience: Decodable {
        case one(String)
        case many([String])

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(String.self) {
                self = .one(value)
            } else {
                self = .many(try container.decode([String].self))
            }
        }

        func contains(_ clientID: String) -> Bool {
            switch self {
            case .one(let value): value == clientID
            case .many(let values): values.contains(clientID)
            }
        }
    }

    static let issuers: Set<String> = ["https://accounts.google.com", "accounts.google.com"]

    let iss: String?
    let aud: Audience?
    let sub: String?

    init?(jwt: String) {
        let segments = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3, let payload = Data(base64URLEncoded: String(segments[1])),
              let claims = try? JSONDecoder().decode(IDTokenClaims.self, from: payload)
        else { return nil }
        self = claims
    }

    func subject(audience: String) -> String? {
        guard let iss, Self.issuers.contains(iss), aud?.contains(audience) == true,
              let sub, !sub.isEmpty else { return nil }
        return sub
    }
}

extension Data {
    init?(base64URLEncoded value: String) {
        var base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        self.init(base64Encoded: base64)
    }
}

private struct OAuthErrorResponse: Decodable {
    let error: String
    let errorDescription: String?

    enum CodingKeys: String, CodingKey {
        case error
        case errorDescription = "error_description"
    }
}

struct OAuthEndpoint: Sendable {
    let configuration: GoogleAuthConfiguration
    let transport: any HTTPTransport

    private var clientPairs: [(String, String)] {
        var pairs = [("client_id", configuration.clientID)]
        if let secret = configuration.clientSecret { pairs.append(("client_secret", secret)) }
        return pairs
    }

    func exchange(code: String, request: AuthorizationRequest) async throws -> TokenResponse {
        try await tokenRequest(clientPairs + [
            ("code", code),
            ("code_verifier", request.pkce.verifier),
            ("redirect_uri", request.redirectURI.absoluteString),
            ("grant_type", "authorization_code"),
        ])
    }

    func refresh(refreshToken: String) async throws -> TokenResponse {
        try await tokenRequest(clientPairs + [
            ("refresh_token", refreshToken),
            ("grant_type", "refresh_token"),
        ])
    }

    func revoke(token: String) async throws {
        let request = FormEncoding.formRequest(url: GoogleEndpoints.revocation, [("token", token)])
        let (data, response) = try await transport.send(request)
        // Google answers 400 invalid_token for a token that is already revoked or expired.
        guard (200..<300).contains(response.statusCode) || response.statusCode == 400 else {
            throw GoogleCalendarError.http(status: response.statusCode, message: String(data: data, encoding: .utf8))
        }
    }

    func accountID(accessToken: String) async throws -> String? {
        var request = URLRequest(url: GoogleEndpoints.tokenInfo)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await transport.send(request)
        guard response.statusCode == 200 else {
            throw GoogleCalendarError.http(status: response.statusCode, message: String(data: data, encoding: .utf8))
        }
        // Google documents "sub" only for tokens that include the openid or profile scope; it may be absent.
        struct TokenInfo: Decodable { let sub: String? }
        let sub = try JSONDecoder().decode(TokenInfo.self, from: data).sub
        return sub.flatMap { $0.isEmpty ? nil : $0 }
    }

    private func tokenRequest(_ pairs: [(String, String)]) async throws -> TokenResponse {
        let request = FormEncoding.formRequest(url: GoogleEndpoints.token, pairs)
        let (data, response) = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            if let error = try? JSONDecoder().decode(OAuthErrorResponse.self, from: data) {
                if error.error == "invalid_grant" { throw GoogleCalendarError.reauthenticationRequired }
                throw GoogleCalendarError.oauth(error: error.error, description: error.errorDescription)
            }
            if response.statusCode == 429 {
                throw GoogleCalendarError.rateLimited(retryAfter: response.retryAfter(now: Date()))
            }
            throw GoogleCalendarError.http(status: response.statusCode, message: String(data: data, encoding: .utf8))
        }
        do {
            return try JSONDecoder().decode(TokenResponse.self, from: data)
        } catch {
            throw GoogleCalendarError.invalidResponse("Token response: \(error)")
        }
    }
}

extension HTTPURLResponse {
    func retryAfter(now: Date) -> TimeInterval? {
        guard let raw = value(forHTTPHeaderField: "Retry-After") else { return nil }
        return RetryAfter.parse(raw, now: now)
    }
}

enum RetryAfter {
    static func parse(_ raw: String, now: Date) -> TimeInterval? {
        let value = raw.trimmingCharacters(in: .whitespaces)
        if let seconds = TimeInterval(value) {
            return seconds.isFinite && seconds >= 0 ? seconds : nil
        }
        guard let date = httpDate(value) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }

    static func httpDate(_ value: String) -> Date? {
        let formats = ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }
}
