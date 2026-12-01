import Foundation
import GoogleCalendarKit
import Synchronization

struct CredentialIdentity: Codable, Equatable, Sendable {
    var sessionID: String
    var accountID: String?
    var email: String?

    func isProvablySameAccount(as other: CredentialIdentity) -> Bool {
        guard let accountID, let otherAccountID = other.accountID else { return false }
        return accountID == otherAccountID
    }
}

final class IdentityRecordingCredentialStore: CredentialStore {
    private struct Recorded {
        var key: String
        var identity: CredentialIdentity
    }

    private let base: any CredentialStore
    private let recorded = Mutex<Recorded?>(nil)

    init(base: any CredentialStore) {
        self.base = base
    }

    var identity: CredentialIdentity? { recorded.withLock { $0?.identity } }

    func data(forKey key: String) throws -> Data? {
        let data = try base.data(forKey: key)
        record(data, forKey: key)
        return data
    }

    func setData(_ data: Data, forKey key: String) throws {
        try base.setData(data, forKey: key)
        record(data, forKey: key)
    }

    func removeData(forKey key: String) throws {
        try base.removeData(forKey: key)
        recorded.withLock { if $0?.key == key { $0 = nil } }
    }

    private func record(_ data: Data?, forKey key: String) {
        let identity = data.flatMap { try? JSONDecoder().decode(CredentialIdentity.self, from: $0) }
        recorded.withLock { current in
            if let identity {
                current = Recorded(key: key, identity: identity)
            } else if current?.key == key {
                current = nil
            }
        }
    }
}
