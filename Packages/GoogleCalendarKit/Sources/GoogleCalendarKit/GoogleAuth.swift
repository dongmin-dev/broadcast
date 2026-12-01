import Foundation
import Observation
import os

public struct AccessToken: Sendable, Hashable {
    public var value: String
    public var sessionID: String

    public init(value: String, sessionID: String) {
        self.value = value
        self.sessionID = sessionID
    }
}

public protocol AccessTokenProvider: Sendable {
    func accessToken(forceRefresh: Bool, session: String?) async throws -> AccessToken
    func isCurrentSession(_ sessionID: String) async -> Bool
}

@MainActor
@Observable
public final class GoogleAuth: AccessTokenProvider {
    public private(set) var isSignedIn: Bool
    public private(set) var accountEmail: String?
    public private(set) var isSigningIn = false

    public let configuration: GoogleAuthConfiguration

    @ObservationIgnored private var credential: StoredCredential?
    @ObservationIgnored private var refreshTask: Task<StoredCredential, any Error>?
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var signInTask: Task<Void, any Error>?
    @ObservationIgnored private var pendingRevocation: Task<Void, Never>?
    @ObservationIgnored private var pendingGrantCleanup: Task<Void, Never>?
    @ObservationIgnored private var accountIDBackfill: Task<Void, Never>?
    @ObservationIgnored private var emailBackfill: Task<Void, Never>?
    @ObservationIgnored var identityLookupTimeout: Duration = .seconds(10)
    @ObservationIgnored private let store: any CredentialStore
    @ObservationIgnored private let endpoint: OAuthEndpoint
    @ObservationIgnored private let transport: any HTTPTransport
    @ObservationIgnored private let userAgent: any AuthorizationUserAgent
    @ObservationIgnored private let now: @Sendable () -> Date
    private static let logger = Logger(subsystem: "GoogleCalendarKit", category: "GoogleAuth")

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
        if let loaded = restored, !loaded.isCompatible(with: configuration) {
            Self.logger.notice("Stored Google credential does not match the client ID or scopes; discarding it")
            try? store.removeCredential()
            restored = nil
        }
        credential = restored
        isSignedIn = restored != nil
        accountEmail = restored?.email
    }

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
        var grant = IssuedGrant(accessToken: tokens.accessToken, refreshToken: refreshToken)
        let newCredential: StoredCredential
        let replaced: StoredCredential?
        do {
            grant.accountID = await accountID(for: tokens)
            newCredential = try await credential(from: tokens, grant: grant, issuedAt: issuedAt)
            try Task.checkCancellation()
            replaced = credential
            try install(newCredential)
        } catch {
            await abandon(grant)
            throw error
        }
        await cleanUpGrant(of: replaced, replacedBy: newCredential)
    }

    private struct IssuedGrant: Sendable {
        let accessToken: String
        let refreshToken: String
        var accountID: String?
    }

    private func accountID(for tokens: TokenResponse) async -> String? {
        if let subject = tokens.subject(audience: configuration.clientID) { return subject }
        return try? await endpoint.accountID(accessToken: tokens.accessToken)
    }

    private func upgradedAccountID(of legacy: StoredCredential) async -> String? {
        if let id = legacy.accountID { return id }
        if let id = try? await endpoint.accountID(accessToken: legacy.accessToken) { return id }
        guard let tokens = try? await endpoint.refresh(refreshToken: legacy.refreshToken) else { return nil }
        return await accountID(for: tokens)
    }

    private func credential(from tokens: TokenResponse, grant: IssuedGrant, issuedAt: Date) async throws -> StoredCredential {
        let granted = tokens.scopes ?? configuration.scopes
        let missing = configuration.scopes.filter { !granted.contains($0) }
        guard missing.isEmpty else { throw GoogleCalendarError.missingScopes(missing) }
        let email = try? await fetchAccountEmail(accessToken: grant.accessToken)
        return StoredCredential(
            accessToken: grant.accessToken,
            accessTokenExpiry: issuedAt.addingTimeInterval(tokens.expiresIn),
            refreshToken: grant.refreshToken,
            grantedScopes: granted,
            email: email,
            accountID: grant.accountID,
            clientID: configuration.clientID
        )
    }

    private func install(_ newCredential: StoredCredential) throws {
        try store.saveCredential(newCredential)
        refreshTask?.cancel()
        refreshTask = nil
        refreshGeneration += 1
        apply(newCredential)
    }

    private func cleanUpGrant(of replaced: StoredCredential?, replacedBy current: StoredCredential) async {
        let previous = pendingGrantCleanup
        let task = Task<Void, Never> {
            await previous?.value
            await revokeGrant(of: replaced, ifOtherAccountThan: current)
        }
        pendingGrantCleanup = task
        await task.value
        if pendingGrantCleanup == task { pendingGrantCleanup = nil }
    }

    private func revokeGrant(of replaced: StoredCredential?, ifOtherAccountThan current: StoredCredential) async {
        guard let replaced, replaced.refreshToken != current.refreshToken, current.accountID != nil else { return }
        let replacedAccountID = await upgradedAccountID(of: replaced)
        guard Self.differentAccounts(replacedAccountID, current.accountID) else { return }
        // Google's revoke endpoint revokes the account's whole grant for this client, not just this token.
        await revoke(replaced.refreshToken)
    }

    private func abandon(_ grant: IssuedGrant) async {
        guard let active = credential else {
            await revoke(grant.refreshToken)
            return
        }
        guard active.refreshToken != grant.refreshToken else { return }
        let endpoint = self.endpoint
        let newAccountID = await Task { () -> String? in
            if let known = grant.accountID { return known }
            return try? await endpoint.accountID(accessToken: grant.accessToken)
        }.value
        guard let newAccountID else {
            if credential == nil { await revoke(grant.refreshToken) }
            return
        }
        let activeAccountID = await Task { await accountIDOfActiveSession(active) }.value
        if credential == nil || Self.differentAccounts(activeAccountID, newAccountID) {
            await revoke(grant.refreshToken)
        } else {
            Self.logger.notice("Abandoned grant may belong to the signed-in account; keeping it")
        }
    }

    private func accountIDOfActiveSession(_ active: StoredCredential) async -> String? {
        if let id = active.accountID { return id }
        if let id = try? await endpoint.accountID(accessToken: active.accessToken) { return id }
        guard (try? await accessToken(forceRefresh: true, session: active.sessionID)) != nil else { return nil }
        await accountIDBackfill?.value
        guard let refreshed = credential, refreshed.sessionID == active.sessionID else { return nil }
        return refreshed.accountID
    }

    private static func differentAccounts(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        return a != b
    }

    public func signOut() async throws {
        signInTask?.cancel()
        accountIDBackfill?.cancel()
        emailBackfill?.cancel()
        refreshTask?.cancel()
        refreshTask = nil
        refreshGeneration += 1
        let old = credential
        try store.removeCredential()
        apply(nil)
        if let old { await revoke(old.refreshToken) }
    }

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
        while true {
            if let cleanup = pendingGrantCleanup {
                await cleanup.value
                if pendingGrantCleanup == cleanup { pendingGrantCleanup = nil }
            } else if let revocation = pendingRevocation {
                await revocation.value
                if pendingRevocation == revocation { pendingRevocation = nil }
            } else {
                return
            }
        }
    }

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

    private func refreshedCredential() async throws -> StoredCredential {
        if let refreshTask { return try await refreshTask.value }
        guard let current = credential else { throw GoogleCalendarError.notSignedIn }
        refreshGeneration += 1
        let generation = refreshGeneration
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
            if updated.accountID == nil {
                updated.accountID = tokens.subject(audience: configuration.clientID)
            }
            guard let active = credential else { throw GoogleCalendarError.notSignedIn }
            guard active.sessionID == current.sessionID else { throw GoogleCalendarError.sessionChanged }
            updated.email = updated.email ?? active.email
            updated.accountID = updated.accountID ?? active.accountID
            commitRefresh(updated)
            backfillIdentity(of: updated)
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

    private func backfillIdentity(of refreshed: StoredCredential) {
        let accessToken = refreshed.accessToken
        let session = refreshed.sessionID
        let timeout = identityLookupTimeout
        if refreshed.accountID == nil {
            let endpoint = self.endpoint
            accountIDBackfill?.cancel()
            accountIDBackfill = Task {
                let found = await Self.withTimeout(timeout) { try? await endpoint.accountID(accessToken: accessToken) }
                guard let accountID = found ?? nil, !Task.isCancelled else { return }
                updateSession(session) { $0.accountID = $0.accountID ?? accountID }
            }
        }
        if refreshed.email == nil {
            let transport = self.transport
            emailBackfill?.cancel()
            emailBackfill = Task {
                let found = await Self.withTimeout(timeout) {
                    try? await Self.fetchAccountEmail(accessToken: accessToken, transport: transport)
                }
                guard let email = found ?? nil, !Task.isCancelled else { return }
                updateSession(session) { $0.email = $0.email ?? email }
            }
        }
    }

    private func updateSession(_ session: String, _ change: (inout StoredCredential) -> Void) {
        guard var active = credential, active.sessionID == session else { return }
        let before = active
        change(&active)
        guard active != before else { return }
        commitRefresh(active)
    }

    func identityBackfillFinished() async {
        await accountIDBackfill?.value
        await emailBackfill?.value
    }

    private nonisolated static func withTimeout<T: Sendable>(
        _ timeout: Duration, _ operation: @escaping @Sendable () async -> T
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func commitRefresh(_ updated: StoredCredential) {
        do {
            try store.saveCredential(updated)
        } catch {
            Self.logger.error("Could not persist refreshed token: \(String(describing: error), privacy: .public)")
        }
        apply(updated)
    }

    private func apply(_ credential: StoredCredential?) {
        self.credential = credential
        if isSignedIn != (credential != nil) { isSignedIn = credential != nil }
        if accountEmail != credential?.email { accountEmail = credential?.email }
    }

    private func fetchAccountEmail(accessToken: String) async throws -> String {
        try await Self.fetchAccountEmail(accessToken: accessToken, transport: transport)
    }

    private nonisolated static func fetchAccountEmail(accessToken: String, transport: any HTTPTransport) async throws -> String {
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
