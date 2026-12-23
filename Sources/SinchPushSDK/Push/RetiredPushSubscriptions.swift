import Foundation
import os

extension AuthModel {
    func hasSameSubscriptionOwner(as other: AuthModel) -> Bool {
        guard clientID == other.clientID, projectID == other.projectID, configID == other.configID,
              region.withoutRelayURL == other.region.withoutRelayURL else { return false }
        switch (sinchIdentity.subscriptionUserID, other.sinchIdentity.subscriptionUserID) {
        case let (.some(user), .some(otherUser)): return user == otherUser
        case (nil, nil):
            if let user = getUserID(), let otherUser = other.getUserID() { return user == otherUser }
            return accessToken == other.accessToken
        default: return false
        }
    }
}

private extension SinchSDKIdentity {
    var subscriptionUserID: String? {
        switch self {
        case .anonymous: return nil
        case let .selfSigned(userId, _), let .selfSignedWithAppSecret(userId, _): return userId
        }
    }
}

/// The authorization and device tokens needed to unsubscribe a retired owner after a restart.
@MainActor
final class RetiredPushSubscriptions {
    struct Entry: Codable, Sendable {
        let authorization: AuthModel
        var tokens: Set<String>
    }

    private let load: () throws -> Data?
    private let save: (Data) -> Bool

    init(load: @escaping () throws -> Data?, save: @escaping (Data) -> Bool) {
        self.load = load
        self.save = save
    }

    static func keychain() -> RetiredPushSubscriptions {
        let keychain = KeychainAuthStorage(service: "com.sinch.push.retired-subscriptions", account: "queue")
        return RetiredPushSubscriptions(load: keychain.loadData, save: keychain.writeData)
    }

    func entries() throws -> [Entry] {
        guard let data = try load() else { return [] }
        return try JSONDecoder().decode([Entry].self, from: data)
    }

    func enqueue(_ authorization: AuthModel, tokens: Set<String>) -> Bool {
        guard !tokens.isEmpty else { return true }
        return update { entries in
            let existing = entries.first { $0.authorization.hasSameSubscriptionOwner(as: authorization) }
            entries.removeAll { $0.authorization.hasSameSubscriptionOwner(as: authorization) }
            entries.append(Entry(authorization: authorization, tokens: tokens.union(existing?.tokens ?? [])))
        }
    }

    @discardableResult
    func acknowledge(_ authorization: AuthModel, token: String) -> Bool {
        update { entries in
            guard let index = entries.firstIndex(where: { $0.authorization.hasSameSubscriptionOwner(as: authorization) }) else { return }
            entries[index].tokens.remove(token)
            if entries[index].tokens.isEmpty { entries.remove(at: index) }
        }
    }

    private func update(_ change: (inout [Entry]) -> Void) -> Bool {
        do {
            var records = try entries()
            change(&records)
            return try save(JSONEncoder().encode(records))
        } catch {
            return false
        }
    }
}

/// A refreshed cleanup credential belongs only to its departing session.
final class RetirementAuthStorage: AuthStorage, Sendable {
    private let value: OSAllocatedUnfairLock<AuthModel?>

    init(_ authorization: AuthModel) { value = OSAllocatedUnfairLock(initialState: authorization) }
    func read() -> AuthModel? { value.withLock { $0 } }
    func save(_ token: AuthModel) { value.withLock { $0 = token } }
    func deleteToken() { value.withLock { $0 = nil } }
}
