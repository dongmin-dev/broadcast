import Foundation
import GoogleCalendarKit
import Observation

@MainActor
protocol GoogleAccountSession: AnyObject {
    var isSignedIn: Bool { get }
    var accountEmail: String? { get }
    var isSigningIn: Bool { get }
    func signIn() async throws
    func signOut() async throws
    func currentSessionID() async -> String?
    func isCurrentSession(_ sessionID: String) async -> Bool
}

extension GoogleAuth: GoogleAccountSession {
    func currentSessionID() async -> String? {
        try? await accessToken(forceRefresh: false, session: nil).sessionID
    }
}

enum GoogleSetup {
    static let guidePath = "docs/google-oauth-setup.md"
    static let guideURL = URL(string: "https://github.com/dongmin-dev/broadcast/blob/main/docs/google-oauth-setup.md")!

    static func configuration(bundle: Bundle = .main) -> GoogleAuthConfiguration? {
        GoogleAuthConfiguration(bundle: bundle)
    }
}

@MainActor
@Observable
final class AccountModel {
    enum Status: Equatable {
        case notConfigured
        case signedOut
        case signingIn
        case signedIn(email: String?)
    }

    private(set) var status: Status
    private(set) var errorMessage: String?
    private(set) var needsReauthentication = false

    @ObservationIgnored private let session: (any GoogleAccountSession)?
    @ObservationIgnored private var reportedAccount: SignedInAccount?
    @ObservationIgnored var onAccountChange: (@MainActor (_ account: SignedInAccount?) -> Void)?
    @ObservationIgnored var onAccountEmailLearned: (@MainActor (_ email: String) -> Void)?
    @ObservationIgnored var onSignInWillStart: (@MainActor () -> Void)?
    @ObservationIgnored var onSignInDidEnd: (@MainActor (_ succeeded: Bool) -> Void)?

    struct SignedInAccount: Equatable {
        var email: String?
    }

    init(session: (any GoogleAccountSession)?) {
        self.session = session
        status = Self.status(of: session)
        reportedAccount = Self.account(of: session)
    }

    var isConfigured: Bool { session != nil }
    var hasWorkingSession: Bool { isSignedIn && !needsReauthentication }
    var isSignedIn: Bool {
        if case .signedIn = status { return true }
        return false
    }
    var email: String? {
        if case .signedIn(let email) = status { return email }
        return nil
    }

    func signIn() async {
        guard let session, status != .signingIn else { return }
        errorMessage = nil
        status = .signingIn
        onSignInWillStart?()
        var succeeded = false
        do {
            try await session.signIn()
            succeeded = true
        } catch {
            if GoogleErrorText.shouldShow(error) { errorMessage = GoogleErrorText.message(for: error) }
        }
        let wasRejected = needsReauthentication
        if succeeded { needsReauthentication = false }
        reload(reportEvenIfUnchanged: succeeded && wasRejected, credentialReplaced: succeeded)
        onSignInDidEnd?(succeeded)
    }

    func sessionWasRejected() {
        reload()
        if isSignedIn { needsReauthentication = true }
    }

    func sessionWasAccepted() {
        needsReauthentication = false
        reload()
    }

    func currentSessionID() async -> String? {
        await session?.currentSessionID()
    }

    func isCurrentSession(_ sessionID: String) async -> Bool {
        await session?.isCurrentSession(sessionID) ?? false
    }

    func signOut() async {
        guard let session else { return }
        errorMessage = nil
        do {
            try await session.signOut()
        } catch {
            errorMessage = GoogleErrorText.message(for: error)
        }
        reload()
    }

    func reload(reportEvenIfUnchanged: Bool = false, credentialReplaced: Bool = false) {
        status = Self.status(of: session)
        if !isSignedIn { needsReauthentication = false }
        let account = Self.account(of: session)
        guard account != reportedAccount || reportEvenIfUnchanged else { return }
        let previous = reportedAccount
        reportedAccount = account
        if !credentialReplaced, let previous, previous.email == nil, let email = account?.email {
            onAccountEmailLearned?(email)
        } else {
            onAccountChange?(account)
        }
    }

    private static func account(of session: (any GoogleAccountSession)?) -> SignedInAccount? {
        guard let session, session.isSignedIn else { return nil }
        return SignedInAccount(email: session.accountEmail)
    }

    private static func status(of session: (any GoogleAccountSession)?) -> Status {
        guard let session else { return .notConfigured }
        if session.isSigningIn { return .signingIn }
        return session.isSignedIn ? .signedIn(email: session.accountEmail) : .signedOut
    }
}
