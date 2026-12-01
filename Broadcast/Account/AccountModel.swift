import Foundation
import GoogleCalendarKit
import Observation

@MainActor
protocol GoogleAccountSession: AnyObject {
    var isSignedIn: Bool { get }
    var accountEmail: String? { get }
    var isSigningIn: Bool { get }
    var credentialIdentity: CredentialIdentity? { get }
    func signIn() async throws
    func signOut() async throws
}

@MainActor
final class GoogleAccountConnection: GoogleAccountSession {
    let auth: GoogleAuth
    private let credentials: IdentityRecordingCredentialStore

    init(configuration: GoogleAuthConfiguration, store: (any CredentialStore)? = nil) {
        let credentials = IdentityRecordingCredentialStore(
            base: store ?? KeychainCredentialStore(service: configuration.keychainService))
        self.credentials = credentials
        auth = GoogleAuth(configuration: configuration, store: credentials)
    }

    var isSignedIn: Bool { auth.isSignedIn }
    var accountEmail: String? { auth.accountEmail }
    var isSigningIn: Bool { auth.isSigningIn }
    var credentialIdentity: CredentialIdentity? { auth.isSignedIn ? credentials.identity : nil }

    func signIn() async throws { try await auth.signIn() }
    func signOut() async throws { try await auth.signOut() }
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

    enum SessionCheck: Hashable {
        case eventSync
        case calendarList
    }

    struct SignedInAccount: Equatable {
        var identity: CredentialIdentity?
    }

    private(set) var status: Status
    private(set) var errorMessage: String?
    private var rejectedBy: Set<SessionCheck> = []

    @ObservationIgnored private let session: (any GoogleAccountSession)?
    @ObservationIgnored private var reportedAccount: SignedInAccount?
    @ObservationIgnored var onAccountChange: (@MainActor (_ account: SignedInAccount?) -> Void)?
    @ObservationIgnored var onSignInWillStart: (@MainActor () -> Void)?
    @ObservationIgnored var onSignInDidEnd: (@MainActor (_ succeeded: Bool) -> Void)?

    init(session: (any GoogleAccountSession)?) {
        self.session = session
        status = Self.status(of: session)
        reportedAccount = Self.account(of: session)
    }

    var isConfigured: Bool { session != nil }
    var needsReauthentication: Bool { !rejectedBy.isEmpty }
    var hasWorkingSession: Bool { isSignedIn && !needsReauthentication }
    var isSignedIn: Bool {
        if case .signedIn = status { return true }
        return false
    }
    var email: String? {
        if case .signedIn(let email) = status { return email }
        return nil
    }
    var identity: CredentialIdentity? { reportedAccount?.identity }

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
        if succeeded { rejectedBy = [] }
        reload()
        onSignInDidEnd?(succeeded)
    }

    func sessionWasRejected(by check: SessionCheck) {
        reload()
        if isSignedIn { rejectedBy.insert(check) }
    }

    func sessionWasAccepted(by check: SessionCheck) {
        rejectedBy.remove(check)
        reload()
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

    func reload() {
        status = Self.status(of: session)
        if !isSignedIn { rejectedBy = [] }
        let account = Self.account(of: session)
        guard account != reportedAccount else { return }
        reportedAccount = account
        onAccountChange?(account)
    }

    private static func account(of session: (any GoogleAccountSession)?) -> SignedInAccount? {
        guard let session, session.isSignedIn else { return nil }
        return SignedInAccount(identity: session.credentialIdentity)
    }

    private static func status(of session: (any GoogleAccountSession)?) -> Status {
        guard let session else { return .notConfigured }
        if session.isSigningIn { return .signingIn }
        return session.isSignedIn ? .signedIn(email: session.accountEmail) : .signedOut
    }
}
