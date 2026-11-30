import Foundation

public enum GoogleCalendarError: Error, Sendable, Equatable {
    case notSignedIn
    case signInInProgress
    case signInCancelled
    case authorizationFailed(error: String, description: String?)
    case stateMismatch
    case missingAuthorizationCode
    case missingScopes([String])
    case reauthenticationRequired
    case oauth(error: String, description: String?)
    case sessionChanged
    case unauthorized
    case forbidden(reason: String?, message: String?)
    case notFound(message: String?)
    case rateLimited(retryAfter: TimeInterval?)
    case offline
    case tooManyResults
    case invalidConfiguration(String)
    case redirectListenerFailed(String)
    case browserUnavailable
    case http(status: Int, message: String?)
    case invalidResponse(String)
    case keychain(OSStatus)
    case network(String)
}

extension GoogleCalendarError {
    static func from(transportError error: any Error) -> any Error {
        if let error = error as? GoogleCalendarError { return error }
        if error is CancellationError { return error }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return CancellationError()
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                 .cannotConnectToHost, .dnsLookupFailed, .timedOut, .dataNotAllowed,
                 .internationalRoamingOff, .callIsActive:
                return GoogleCalendarError.offline
            default:
                return GoogleCalendarError.network(urlError.localizedDescription)
            }
        }
        return GoogleCalendarError.network(String(describing: error))
    }
}
