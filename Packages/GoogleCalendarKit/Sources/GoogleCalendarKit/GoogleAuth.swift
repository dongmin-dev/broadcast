import Foundation
import Observation
import os

/// An OAuth access token and the sign-in session it belongs to.
public struct AccessToken: Sendable, Hashable {
    public var value: String
    /// Stable for one sign-in (it survives token refresh); changes on sign-out or re-sign-in.
    public var sessionID: String

    public init(value: String, sessionID: String) {
        self.value = value
        self.sessionID = sessionID
    }
}

/// Supplies OAuth access tokens to ``GoogleCalendarClient``.
public protocol AccessTokenProvider: Sendable {
    /// Returns a valid access token, refreshing it first when it is about to expire or
    /// when `forceRefresh` is `true` (used after the API answered 401).
    ///
    /// With a non-nil `session`, throws ``GoogleCalendarError/sessionChanged`` (or
    /// ``GoogleCalendarError/notSignedIn``) instead of returning a token of another session.
    func accessToken(forceRefresh: Bool, session: String?) async throws -> AccessToken
    /// Whether `sessionID` is still the signed-in session.
    func isCurrentSession(_ sessionID: String) async -> Bool
}

/// Google sign-in, token storage and refresh.
///
/// Observable on the main actor, so a settings view can read ``isSignedIn`` and
/// ``accountEmail`` directly. Tokens live in the Keychain (by default) and access tokens
/// are refreshed automatically; concurrent refreshes are coalesced into one request.
@MainActor
@Observable
public final class GoogleAuth: AccessTokenProvider {
    /// Whether a refresh token is stored.
    public private(set) var isSignedIn: Bool
    /// Email address of the signed-in account (the primary calendar's ID), for display.
    public private(set) var accountEmail: String?
    /// Whether ``signIn()`` is running (waiting for an earlier revocation or the browser).
    public private(set) var isSigningIn = false

    public let configuration: GoogleAuthConfiguration

    @ObservationIgnored private var credential: StoredCredential?
    @ObservationIgnored private var refreshTask: Task<StoredCredential, any Error>?
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var signInTask: Task<Void, any Error>?
    /// The last revocation request; later ones chain after it.
    @ObservationIgnored private var pendingRevocation: Task<Void, Never>?
    @ObservationIgnored private let store: any CredentialStore
    @ObservationIgnored private let endpoint: OAuthEndpoint
    @ObservationIgnored private let transport: any HTTPTransport
    @ObservationIgnored private let userAgent: any AuthorizationUserAgent
    @ObservationIgnored private let now: @Sendable () -> Date
    private static let logger = Logger(subsystem: "GoogleCalendarKit", category: "GoogleAuth")

    /// - Parameters:
    ///   - configuration: OAuth client values.
    ///   - store: Where tokens are kept. Defaults to the Keychain under `configuration.keychainService`.
    ///   - transport: HTTP transport. Defaults to `URLSession.shared`.
    ///   - userAgent: Presents the consent page. Defaults to the browser + loopback listener.
    ///   - now: Clock, for tests.
    public init(
        configuration: GoogleAuthConfiguration,
        store: (any CredentialStore)? = nil,
        transport: any HTTPTransport = URLSessionTransport(),
        userAgent: any AuthorizationUserAgent = LoopbackAuthorizationUserAgent(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.configuration = configuration
        let store = store ?? KeychainCredentialStore(service: configuration.keychainService)
        self.store = store
        self.transport = transport
        self.endpoint = OAuthEndpoint(configuration: configuration, transport: transport)
        self.userAgent = userAgent
        self.now = now
        var restored: StoredCredential?
        do {
            restored = try store.loadCredential()
        } catch {
            Self.logger.error("Could not load stored Google credential: \(String(describing: error), privacy: .public)")
        }
        // A credential from another OAuth client, or one missing a now-required scope,
        // would only fail later; drop it so the user is asked to sign in again.
        if let loaded = restored, !loaded.isCompatible(with: configuration) {
            Self.logger.notice("Stored Google credential does not match the client ID or scopes; discarding it")
            try? store.removeCredential()
            restored = nil
        }
        credential = restored
        isSignedIn = restored != nil
        accountEmail = restored?.email
    }

    // MARK: Sign in / out

    /// Opens Google's consent page in the browser, waits for the redirect, exchanges the
    /// code for tokens and stores them. Cancelling the calling task cancels the sign-in.
    /// If a sign-out's revocation request is still running, waits for it first, so that
    /// a late revocation cannot invalidate the new tokens.
    public func signIn() async throws {
        guard signInTask == nil else { throw GoogleCalendarError.signInInProgress }
        let task = Task { try await performSignIn() }
        signInTask = task
        isSigningIn = true
        defer {
            signInTask = nil
            isSigningIn = false
        }
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch is CancellationError {
            throw GoogleCalendarError.signInCancelled
        }
    }

    private func performSignIn() async throws {
        await waitForPendingRevocations()
        try Task.checkCancellation()

        let configuration = self.configuration
        let pkce = PKCE.generate()
        let state = makeOAuthState()
        let redirect: URL
        do {
            redirect = try await userAgent.authorize(configuration: configuration, expectedState: state) { redirectURI in
                AuthorizationRequest(configuration: configuration, redirectURI: redirectURI, pkce: pkce, state: state).url
            }
        } catch is CancellationError {
            throw GoogleCalendarError.signInCancelled
        }
        let redirectURI = try Self.redirectURI(from: redirect)
        let request = AuthorizationRequest(configuration: configuration, redirectURI: redirectURI, pkce: pkce, state: state)
        let code = try request.authorizationCode(from: redirect)
        let tokens = try await endpoint.exchange(code: code, request: request)
        let issuedAt = now()

        guard let refreshToken = tokens.refreshToken else {
            throw GoogleCalendarError.invalidResponse("Google did not return a refresh token")
        }
        let granted = tokens.scopes ?? configuration.scopes
        let missing = configuration.scopes.filter { !granted.contains($0) }
        guard missing.isEmpty else {
            await discardIncompleteGrant(tokens, refreshToken: refreshToken)
            throw GoogleCalendarError.missingScopes(missing)
        }

        var newCredential = StoredCredential(
            accessToken: tokens.accessToken,
            accessTokenExpiry: issuedAt.addingTimeInterval(tokens.expiresIn),
            refreshToken: refreshToken,
            grantedScopes: granted,
            email: nil,
            clientID: configuration.clientID
        )
        newCredential.email = try? await fetchAccountEmail(accessToken: tokens.accessToken)
        // signOut() may have run during the last suspension; it cancels this task.
        try Task.checkCancellation()

        // Install the replacement first. If saving fails, the previous session stays intact.
        let old = credential
        try store.saveCredential(newCredential)
        refreshTask?.cancel()
        refreshTask = nil
        refreshGeneration += 1
        apply(newCredential)

        // Then clean up the previous account's grant. Revoking at Google revokes the whole
        // grant for an account, so only do it when the old token is known to belong to a
        // different account; otherwise it would also invalidate the tokens just installed.
        if let old, old.refreshToken != refreshToken, Self.differentAccounts(old.email, newCredential.email) {
            await revoke(old.refreshToken)
        }
    }

    /// Handles a token response that lacks required scopes. Its refresh token is revoked
    /// only when that cannot hurt the active session: when there is none, or when the
    /// new grant is known to be for a different account.
    private func discardIncompleteGrant(_ tokens: TokenResponse, refreshToken: String) async {
        guard let active = credential else {
            await revoke(refreshToken)
            return
        }
        let newEmail = try? await fetchAccountEmail(accessToken: tokens.accessToken)
        if Self.differentAccounts(active.email, newEmail) {
            await revoke(refreshToken)
        } else {
            Self.logger.notice("Incomplete consent for the signed-in account (or unknown account); keeping its grant")
        }
    }

    private static func differentAccounts(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        return a.caseInsensitiveCompare(b) != .orderedSame
    }

    /// Revokes the refresh token at Google (best effort; failures such as being offline
    /// are ignored) and deletes the stored tokens. A ``signIn()`` started meanwhile waits
    /// until the revocation request has finished.
    public func signOut() async throws {
        signInTask?.cancel()
        refreshTask?.cancel()
        refreshTask = nil
        refreshGeneration += 1
        let old = credential
        try store.removeCredential()
        apply(nil)
        if let old { await revoke(old.refreshToken) }
    }

    /// Sends a revocation request after any earlier one, and waits for it. It runs in its
    /// own task, so cancelling the caller does not abandon it halfway.
    private func revoke(_ token: String) async {
        let previous = pendingRevocation
        let endpoint = self.endpoint
        let task = Task<Void, Never> {
            await previous?.value
            do {
                try await endpoint.revoke(token: token)
            } catch {
                Self.logger.notice("Token revocation failed (ignored): \(String(describing: error), privacy: .public)")
            }
        }
        pendingRevocation = task
        await task.value
        if pendingRevocation == task { pendingRevocation = nil }
    }

    private func waitForPendingRevocations() async {
        while let task = pendingRevocation {
            await task.value
            if pendingRevocation == task { pendingRevocation = nil }
        }
    }

    // MARK: Tokens

    /// A valid access token for the current session.
    public func accessToken(forceRefresh: Bool = false) async throws -> String {
        try await accessToken(forceRefresh: forceRefresh, session: nil).value
    }

    public func accessToken(forceRefresh: Bool, session: String?) async throws -> AccessToken {
        guard let credential else {
            throw GoogleCalendarError.notSignedIn
        }
        if let session, credential.sessionID != session { throw GoogleCalendarError.sessionChanged }
        if !forceRefresh, credential.isAccessTokenValid(at: now()) {
            return AccessToken(value: credential.accessToken, sessionID: credential.sessionID)
        }
        let refreshed = try await refreshedCredential()
        if let session, refreshed.sessionID != session { throw GoogleCalendarError.sessionChanged }
        return AccessToken(value: refreshed.accessToken, sessionID: refreshed.sessionID)
    }

    public func isCurrentSession(_ sessionID: String) async -> Bool {
        credential?.sessionID == sessionID
    }

    /// Refreshes the access token, sharing one in-flight task between callers. The task
    /// also commits the new credential, so every caller sees it once the task finishes.
    private func refreshedCredential() async throws -> StoredCredential {
        if let refreshTask { return try await refreshTask.value }
        guard let current = credential else { throw GoogleCalendarError.notSignedIn }
        refreshGeneration += 1
        let generation = refreshGeneration
        // Inherits the main actor, and starts only after `refreshTask` is assigned below.
        let task = Task<StoredCredential, any Error> {
            defer { if refreshGeneration == generation { refreshTask = nil } }
            return try await performRefresh(from: current)
        }
        refreshTask = task
        return try await task.value
    }

    private func performRefresh(from current: StoredCredential) async throws -> StoredCredential {
        do {
            let tokens = try await endpoint.refresh(refreshToken: current.refreshToken)
            var updated = current
            updated.accessToken = tokens.accessToken
            updated.accessTokenExpiry = now().addingTimeInterval(tokens.expiresIn)
            if let rotated = tokens.refreshToken { updated.refreshToken = rotated }
            if let scopes = tokens.scopes { updated.grantedScopes = scopes }
            if updated.email == nil {
                updated.email = try? await fetchAccountEmail(accessToken: updated.accessToken)
            }
            // Drop the result if the user signed out or switched accounts meanwhile.
            guard let active = credential else { throw GoogleCalendarError.notSignedIn }
            guard active.sessionID == current.sessionID else { throw GoogleCalendarError.sessionChanged }
            commitRefresh(updated)
            return updated
        } catch GoogleCalendarError.reauthenticationRequired {
            Self.logger.notice("Refresh token rejected; clearing the session")
            if credential?.sessionID == current.sessionID {
                try? store.removeCredential()
                apply(nil)
            }
            throw GoogleCalendarError.reauthenticationRequired
        }
    }

    private func commitRefresh(_ updated: StoredCredential) {
        do {
            try store.saveCredential(updated)
        } catch {
            // The new access token is still usable in memory.
            Self.logger.error("Could not persist refreshed token: \(String(describing: error), privacy: .public)")
        }
        apply(updated)
    }

    private func apply(_ credential: StoredCredential?) {
        self.credential = credential
        if isSignedIn != (credential != nil) { isSignedIn = credential != nil }
        if accountEmail != credential?.email { accountEmail = credential?.email }
    }

    /// The primary calendar's ID is the account's email address; this avoids requesting
    /// the extra `email` scope.
    private func fetchAccountEmail(accessToken: String) async throws -> String {
        var request = URLRequest(url: GoogleEndpoints.calendarAPI.appending(path: "users/me/calendarList/primary"))
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await transport.send(request)
        guard response.statusCode == 200 else {
            throw GoogleCalendarError.http(status: response.statusCode, message: nil)
        }
        struct Primary: Decodable { let id: String }
        return try JSONDecoder().decode(Primary.self, from: data).id
    }

    private static func redirectURI(from redirect: URL) throws -> URL {
        guard var components = URLComponents(url: redirect, resolvingAgainstBaseURL: false) else {
            throw GoogleCalendarError.invalidResponse("Malformed redirect URL")
        }
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { throw GoogleCalendarError.invalidResponse("Malformed redirect URL") }
        return url
    }
}
