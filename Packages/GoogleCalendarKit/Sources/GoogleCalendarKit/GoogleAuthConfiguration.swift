import Foundation

public struct GoogleAuthConfiguration: Sendable, Hashable {
    public static let eventsReadOnlyScope = "https://www.googleapis.com/auth/calendar.events.readonly"
    public static let calendarListReadOnlyScope = "https://www.googleapis.com/auth/calendar.calendarlist.readonly"
    public static let defaultScopes = [eventsReadOnlyScope, calendarListReadOnlyScope]
    public static let identityScope = "openid"

    public static let clientIDInfoPlistKey = "GoogleClientID"
    public static let clientSecretInfoPlistKey = "GoogleClientSecret"

    public var clientID: String
    // Google's token endpoint expects the Desktop client secret although it is not confidential.
    public var clientSecret: String?
    public var scopes: [String]
    public var redirectHost: String
    public var redirectPath: String
    public var redirectPort: UInt16?
    public var keychainService: String
    public var loginHint: String?

    public init(
        clientID: String,
        clientSecret: String? = nil,
        scopes: [String] = GoogleAuthConfiguration.defaultScopes,
        redirectHost: String = "127.0.0.1",
        redirectPath: String = "/oauth2redirect",
        redirectPort: UInt16? = nil,
        keychainService: String = "GoogleCalendarKit",
        loginHint: String? = nil
    ) {
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.scopes = scopes
        self.redirectHost = redirectHost
        self.redirectPath = redirectPath.hasPrefix("/") ? redirectPath : "/" + redirectPath
        self.redirectPort = redirectPort
        self.keychainService = keychainService
        self.loginHint = loginHint
    }

    public init?(bundle: Bundle = .main, keychainService: String = "GoogleCalendarKit") {
        guard let clientID = Self.resolvedValue(bundle.object(forInfoDictionaryKey: Self.clientIDInfoPlistKey)) else {
            return nil
        }
        self.init(
            clientID: clientID,
            clientSecret: Self.resolvedValue(bundle.object(forInfoDictionaryKey: Self.clientSecretInfoPlistKey)),
            keychainService: keychainService
        )
    }

    static func resolvedValue(_ value: Any?) -> String? {
        guard let string = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !string.isEmpty, !string.hasPrefix("$(") else { return nil }
        return string
    }

    var requestedScopes: [String] {
        [Self.identityScope] + scopes.filter { $0 != Self.identityScope }
    }

    func encodedRedirectPath() throws -> String {
        let uri = try redirectURI(port: 1)
        guard let path = URLComponents(url: uri, resolvingAgainstBaseURL: false)?.percentEncodedPath else {
            throw GoogleCalendarError.invalidConfiguration("Cannot encode redirect path \(redirectPath)")
        }
        return path
    }

    func redirectURI(port: UInt16) throws -> URL {
        let host = redirectHost.contains(":") && !redirectHost.hasPrefix("[") ? "[\(redirectHost)]" : redirectHost
        guard let url = URL(string: "http://\(host):\(port)\(redirectPath)"), url.host() != nil, url.port == Int(port) else {
            throw GoogleCalendarError.invalidConfiguration("Cannot build a redirect URI from host \(redirectHost) and path \(redirectPath)")
        }
        return url
    }
}

enum GoogleEndpoints {
    static let authorization = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    static let token = URL(string: "https://oauth2.googleapis.com/token")!
    static let revocation = URL(string: "https://oauth2.googleapis.com/revoke")!
    static let tokenInfo = URL(string: "https://oauth2.googleapis.com/tokeninfo")!
    static let calendarAPI = URL(string: "https://www.googleapis.com/calendar/v3")!
}
