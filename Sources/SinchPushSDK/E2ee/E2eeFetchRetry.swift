import CryptoKit
import Foundation
import Security
import SinchPushSDKNotificationExtension

/// The key that seals the retry set's file. A seam: the Keychain holds it live, tests pass a fixed one.
protocol E2eeSecretKeyProviding: Sendable {
    /// The 256-bit key, made on first use. `nil` when the store cannot be read now (before the first unlock).
    func key() -> SymmetricKey?
    /// Forgets the key (logout): a file sealed with it can never be read again.
    func delete()
}

/// A Keychain item of the app alone (no access group: the extension never reads the retry set),
/// `AfterFirstUnlockThisDeviceOnly`, like the SDK's other Keychain items.
final class KeychainE2eeSecretKeyProvider: E2eeSecretKeyProviding, @unchecked Sendable {
    private let service: String
    private let account: String
    private let lock = NSLock()

    init(service: String = "com.sinch.push.e2ee", account: String = "retry-vault") {
        self.service = service
        self.account = account
    }

    func key() -> SymmetricKey? {
        lock.withLock {
            var query = baseQuery
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            switch SecItemCopyMatching(query as CFDictionary, &result) {
            case errSecSuccess:
                if let data = result as? Data, data.count == 32 { return SymmetricKey(data: data) }
                SecItemDelete(baseQuery as CFDictionary)
                return makeKey()
            case errSecItemNotFound:
                return makeKey()
            default:
                // Not readable now (before the first unlock): never replace a key that may exist.
                return nil
            }
        }
    }

    func delete() {
        lock.withLock { _ = SecItemDelete(baseQuery as CFDictionary) }
    }

    private var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private func makeKey() -> SymmetricKey? {
        let key = SymmetricKey(size: .bits256)
        var attributes = baseQuery
        attributes[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess ? key : nil
    }
}

/// The hints whose fetch failed (CONTRACT 3.3): at most 10, kept 72 hours, keyed by message id and the visible
/// `sinch.push.sid`. The app drains it on foreground.
///
/// The fetch tokens in it are bearer credentials for 72 hours, so the file is sealed (ChaCha20-Poly1305) with a key held in
/// the Keychain. Reads and writes decrypt and encrypt: call them off the main thread and off the relay's scheduler.
final class E2eeFetchRetry: @unchecked Sendable {
    static let capacity = 10
    static let maxAge: TimeInterval = 72 * 60 * 60

    struct Entry: Codable, Equatable, Sendable {
        var messageId: String
        var sid: String?
        var token: String
        /// `apns` or `relay`: where the hint arrived.
        var source: String
        var addedAt: Double
        /// The user tapped the notification this hint came from: its content is wanted in the app (H19). Absent for a hint
        /// the sweep or a foreground fetch started, which the sweep alone owns in the mode without an extension.
        var tapped: Bool?

        init(messageId: String, sid: String?, token: String, source: String, addedAt: Double, tapped: Bool? = nil) {
            self.messageId = messageId
            self.sid = sid
            self.token = token
            self.source = source
            self.addedAt = addedAt
            self.tapped = tapped
        }
    }

    private static let fileName = "e2ee-fetch-retry.bin"
    private let container: ReportContainer
    private let keys: any E2eeSecretKeyProviding
    private let now: @Sendable () -> Date
    private let lock = NSLock()

    init(container: ReportContainer, keys: any E2eeSecretKeyProviding = KeychainE2eeSecretKeyProvider(),
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.container = container
        self.keys = keys
        self.now = now
    }

    /// Adds a hint, replacing an entry of the same message. Past ten the oldest goes. An entry the user tapped stays tapped
    /// when a later failure of the same message adds it again.
    func add(messageId: String, sid: String?, token: String, source: String, tapped: Bool = false) {
        guard !messageId.isEmpty, !token.isEmpty else { return }
        lock.withLock {
            guard var entries = load() else { return }
            let wasTapped = entries.contains { $0.messageId == messageId && $0.tapped == true }
            entries.removeAll { $0.messageId == messageId }
            entries.append(Entry(messageId: messageId, sid: sid, token: token, source: source,
                                 addedAt: now().timeIntervalSince1970, tapped: (tapped || wasTapped) ? true : nil))
            if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
            save(entries)
        }
    }

    /// The entries within 72 hours, oldest first. Empty when the file cannot be read now.
    func entries() -> [Entry] {
        lock.withLock { load() ?? [] }
    }

    func remove(messageId: String) {
        lock.withLock {
            guard var entries = load() else { return }
            let before = entries.count
            entries.removeAll { $0.messageId == messageId }
            if entries.count != before { save(entries) }
        }
    }

    /// Forgets every entry and the key (logout).
    func removeAll() {
        lock.withLock {
            if let url = fileURL { try? FileManager.default.removeItem(at: url) }
            keys.delete()
        }
    }

    private var fileURL: URL? {
        container.directory?.appendingPathComponent(Self.fileName)
    }

    /// `nil` when the file exists and cannot be opened now: callers then change nothing, so the entries survive.
    private func load() -> [Entry]? {
        guard let url = fileURL, FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let key = keys.key(), let data = try? Data(contentsOf: url) else { return nil }
        guard let box = try? ChaChaPoly.SealedBox(combined: data), let plain = try? ChaChaPoly.open(box, using: key),
              let entries = try? JSONDecoder().decode([Entry].self, from: plain) else {
            // Sealed with a key that is gone, or damaged: nothing in it can be read, so it starts empty.
            return []
        }
        let oldest = now().timeIntervalSince1970 - Self.maxAge
        return entries.filter { $0.addedAt >= oldest }
    }

    private func save(_ entries: [Entry]) {
        guard let url = fileURL, let key = keys.key(), let plain = try? JSONEncoder().encode(entries),
              let box = try? ChaChaPoly.seal(plain, using: key) else { return }
        _ = container.write(box.combined, to: url)
    }
}
