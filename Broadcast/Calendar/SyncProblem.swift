import Foundation
import GoogleCalendarKit

enum SyncProblem: Equatable, Sendable {
    case offline
    case signInRequired
    case failed(String)

    init(_ error: any Error) {
        guard let error = error as? GoogleCalendarError else {
            self = .failed(error.localizedDescription)
            return
        }
        switch error {
        case .offline:
            self = .offline
        case .notSignedIn, .reauthenticationRequired, .unauthorized, .missingScopes:
            self = .signInRequired
        default:
            self = .failed(GoogleErrorText.message(for: error))
        }
    }
}

enum GoogleErrorText {
    static func message(for error: any Error) -> String {
        guard let error = error as? GoogleCalendarError else { return error.localizedDescription }
        switch error {
        case .offline, .network:
            return "Broadcast can’t reach Google. Check your internet connection."
        case .signInCancelled:
            return "Sign-in was cancelled."
        case .signInInProgress:
            return "Sign-in is already in progress in your browser."
        case .missingScopes:
            return "Broadcast needs both calendar permissions. Sign in again and leave both boxes ticked."
        case .notSignedIn, .reauthenticationRequired, .unauthorized:
            return "Your Google session has ended. Sign in again."
        case .browserUnavailable:
            return "Broadcast couldn’t open your web browser for sign-in."
        case .redirectListenerFailed:
            return "Broadcast couldn’t receive the response from Google. Try signing in again."
        case .stateMismatch, .missingAuthorizationCode, .authorizationFailed, .oauth:
            return "Google didn’t complete the sign-in. Try again."
        case .forbidden(_, let message):
            return message.map { "Google refused the request: \($0)" } ?? "Google refused the request."
        case .rateLimited:
            return "Google is limiting requests. Broadcast will try again shortly."
        case .notFound:
            return "A calendar you chose no longer exists."
        case .tooManyResults:
            return "Your calendar returned more events than Broadcast can read."
        case .invalidConfiguration(let detail):
            return "Google sign-in is misconfigured: \(detail)"
        case .keychain(let status):
            return "Broadcast couldn’t use the Keychain (error \(status))."
        case .sessionChanged:
            return "Your Google account changed while syncing."
        case .http(let status, _):
            return "Google returned an error (HTTP \(status))."
        case .invalidResponse:
            return "Google sent a response Broadcast couldn’t read."
        }
    }

    static func shouldShow(_ error: any Error) -> Bool {
        if error is CancellationError || error is CalendarSync.Superseded { return false }
        return (error as? GoogleCalendarError) != .signInCancelled
    }
}
