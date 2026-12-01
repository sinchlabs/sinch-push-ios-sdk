import Foundation

/// One device key (CONTRACT E14, F5). The record carries `app_id`, `installation_id` and `user_hash` because the
/// notification service extension builds the HPKE `info` from them and never from the push (E6, M6).
package struct E2eeKeyRecord: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// `pending` until a Subscribe carrying the kid succeeds, `current` for the registered key, `previous` for the one
    /// kept during grace after a newer key was registered.
    package enum State: String, Codable, Sendable {
        case pending, current, previous
    }

    /// base64url of `SHA-256(public_key)[0:8]`, 11 characters.
    package var kid: String
    /// The X25519 private key, 32 raw bytes.
    package var sk: Data
    package var state: State
    /// Generation time, unix seconds.
    package var createdAt: Int64
    /// Set when a Subscribe carrying this kid succeeded (unix seconds); unset on a `pending` key. A `previous` key
    /// keeps its own.
    package var registeredAt: Int64?
    /// The Chat JWT `appId` claim, byte-exact as issued (1-128 bytes).
    package var appId: String
    /// The lowercase canonical installation UUID.
    package var installationId: String
    /// Lowercase hex `SHA-256(app_id || 0x00 || user_id)`, 64 characters.
    package var userHash: String

    package init(kid: String, sk: Data, state: State, createdAt: Int64, registeredAt: Int64? = nil, appId: String,
                 installationId: String, userHash: String) {
        self.kid = kid
        self.sk = sk
        self.state = state
        self.createdAt = createdAt
        self.registeredAt = registeredAt
        self.appId = appId
        self.installationId = installationId
        self.userHash = userHash
    }

    private enum CodingKeys: String, CodingKey {
        case kid, sk, state
        case createdAt = "created_at"
        case registeredAt = "registered_at"
        case appId = "app_id"
        case installationId = "installation_id"
        case userHash = "user_hash"
    }

    /// Never prints the private key: a record in a log line, a debugger or a failed assertion shows its ids and state only (R15).
    package var description: String {
        "E2eeKeyRecord(kid: \(kid), state: \(state.rawValue), createdAt: \(createdAt), registeredAt: "
            + "\(registeredAt.map(String.init) ?? "nil"), sk: <redacted>)"
    }

    package var debugDescription: String { description }

    /// What the opener needs. `nil` for a record whose kid is not 8 bytes of base64url.
    package var heldKey: E2eeKey? {
        guard let kidBytes = E2eeBase64URL.decode(kid), kidBytes.count == E2eeEnvelope.kidLength else { return nil }
        return E2eeKey(kid: kidBytes, privateKey: sk, appId: appId, installationId: installationId)
    }
}

/// What reading the key store found. Only `corrupt` and `absent` may lead to a new key: an `unavailable` store (before
/// the first unlock, a locked file) never regenerates, because a new key would orphan messages in flight.
package enum E2eeKeyStoreRead: Equatable, Sendable {
    /// No key was ever stored (or the store was wiped).
    case absent
    case records([E2eeKeyRecord])
    /// The store exists and cannot be read now. Transient.
    case unavailable
    /// The store was read and is not a key record.
    case corrupt
}

/// The small storage seam under the key store (H9): an App Group file now, a Keychain adapter after the on-device N0
/// spike. One definition of the record, one persistence rule.
package protocol E2eeKeyStorage: Sendable {
    func read() -> E2eeKeyStoreRead
    /// Replaces the stored records. `false` when nothing was written.
    @discardableResult func write(_ records: [E2eeKeyRecord]) -> Bool
    /// Removes every stored key.
    func delete()
}

/// The key store as a file (H9): `e2ee-keys.json` as `v1` JSON `{"v":1,"keys":[...]}`, in the App Group, or in the app's own
/// container in the mode without an extension (H19: the same file in either place, see ``E2eeKeyLocation``).
///
/// Protected `completeUntilFirstUserAuthentication`, so a push that arrives before the first unlock reads nothing
/// (`unavailable`, which the opener answers `no_key`, and the fallback text stays). Excluded from backup after every
/// write, written atomically. Weaker than a Keychain item: no hardware-backed layer, and any process of the App Group
/// can read it. Readable by the app and the extension, written by the app.
package struct SharedFileE2eeKeyStore: E2eeKeyStorage, E2eeKeyReader {
    private struct Stored: Codable {
        var v = 1
        var keys: [E2eeKeyRecord]
    }

    package static let fileName = "e2ee-keys.json"
    private static let lockName = "e2ee-keys.lock"
    private let container: ReportContainer
    private let privateContainer: ReportContainer?
    private let location: @Sendable () -> E2eeKeyLocation
    private let readsAlternate: Bool

    /// - Parameters:
    ///   - container: Where the keys live in ``E2eeKeyLocation/appGroup`` (the App Group when it has one).
    ///   - privateContainer: Where they live in ``E2eeKeyLocation/appPrivate``. `nil`: the app's own Application Support
    ///     (the directory override of `container`, which tests use, is kept).
    ///   - location: Where the keys are written now. The extension keeps the default; the app moves it with its E2EE mode.
    ///   - readsAlternate: A read that finds nothing in `location` looks at the other place too, and a delete clears both.
    ///     Only the app sets it: the extension never reads the app's private storage.
    package init(container: ReportContainer, privateContainer: ReportContainer? = nil,
                 location: @escaping @Sendable () -> E2eeKeyLocation = { .appGroup }, readsAlternate: Bool = false) {
        self.container = container
        self.privateContainer = privateContainer
        self.location = location
        self.readsAlternate = readsAlternate
    }

    package func read() -> E2eeKeyStoreRead {
        let preferred = location()
        let first = read(in: container(for: preferred))
        guard readsAlternate, case .absent = first, let other = alternate(of: preferred) else { return first }
        return read(in: container(for: other))
    }

    @discardableResult
    package func write(_ records: [E2eeKeyRecord]) -> Bool {
        let preferred = location()
        guard write(records, in: container(for: preferred)) else { return false }
        // The keys are in one place: a copy left in the other one is the old home of a mode that was left.
        if readsAlternate, let other = alternate(of: preferred) { delete(in: container(for: other)) }
        return true
    }

    package func delete() {
        let preferred = location()
        delete(in: container(for: preferred))
        if readsAlternate, let other = alternate(of: preferred) { delete(in: container(for: other)) }
    }

    /// Moves the keys to ``E2eeKeyLocation`` `location()` when they are in the other place, so a mode switch keeps the key
    /// the server holds: it is copied first and only then removed from the old place, so a crash in between leaves both
    /// copies (the preferred one wins, and the stale one goes at the next call). Where the preferred place already holds
    /// keys, the other place only loses its copy.
    package func moveToPreferred() {
        let preferred = location()
        guard let other = alternate(of: preferred) else { return }
        let target = container(for: preferred)
        let source = container(for: other)
        switch read(in: target) {
        case .absent:
            switch read(in: source) {
            case .records(let records):
                if write(records, in: target) { delete(in: source) }
            case .corrupt:
                delete(in: source)
            case .absent, .unavailable:
                break
            }
        case .records:
            if case .unavailable = read(in: source) { return }
            delete(in: source)
        case .corrupt, .unavailable:
            break
        }
    }

    private func container(for place: E2eeKeyLocation) -> ReportContainer {
        switch place {
        case .appGroup: container
        case .appPrivate: privateContainer ?? container.resolved(appGroup: nil)
        }
    }

    /// The other place, `nil` when both are the same directory (no App Group, so there is only the app's own storage).
    private func alternate(of place: E2eeKeyLocation) -> E2eeKeyLocation? {
        let other: E2eeKeyLocation = place == .appGroup ? .appPrivate : .appGroup
        guard let here = fileURL(in: container(for: place)), let there = fileURL(in: container(for: other)),
              here.path != there.path else { return nil }
        return other
    }

    private func read(in container: ReportContainer) -> E2eeKeyStoreRead {
        guard let url = fileURL(in: container) else { return .unavailable }
        return container.withFileLock(named: Self.lockName) {
            guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
            guard let data = try? Data(contentsOf: url) else { return .unavailable }
            guard let stored = try? JSONDecoder().decode(Stored.self, from: data), stored.v == 1 else { return .corrupt }
            return .records(stored.keys)
        }
    }

    private func write(_ records: [E2eeKeyRecord], in container: ReportContainer) -> Bool {
        guard let url = fileURL(in: container), let data = try? JSONEncoder().encode(Stored(keys: records)) else {
            return false
        }
        return container.withFileLock(named: Self.lockName) { container.write(data, to: url) }
    }

    private func delete(in container: ReportContainer) {
        guard let url = fileURL(in: container) else { return }
        container.withFileLock(named: Self.lockName) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Every key the device holds, `pending`, `current` and `previous` (E17 step 5). Nothing while the store is
    /// unreadable.
    package func heldKeys() -> [E2eeKey] {
        guard case .keys(let keys) = heldKeysRead() else { return [] }
        return keys
    }

    /// One read: an unreadable store is `unavailable` (D12), an absent or corrupt one holds nothing.
    package func heldKeysRead() -> E2eeHeldKeys {
        switch read() {
        case .unavailable: return .unavailable
        case .records(let records): return .keys(records.compactMap(\.heldKey))
        case .absent, .corrupt: return .keys([])
        }
    }

    private func fileURL(in container: ReportContainer) -> URL? {
        container.directory?.appendingPathComponent(Self.fileName)
    }
}

/// Where the key store keeps the keys (H19). The file format, protection and backup exclusion are the same in both.
package enum E2eeKeyLocation: Sendable, Equatable {
    /// The App Group container, shared with the notification service extension (without an App Group, the app's own storage).
    case appGroup
    /// The app's own Application Support, never shared: the mode without a notification service extension.
    case appPrivate
}

/// The two persisted markers of the withdraw rule (F9), outside the key record, plus the re-send throttle (E17).
package struct E2eeMarkers: Codable, Equatable, Sendable {
    /// Set when any Subscribe carrying a key succeeded on this installation. Cleared by a successful withdraw and by
    /// `removeIdentity`; a regenerate keeps it.
    package var registeredOnce = false
    /// Set when the device lost the ability to decrypt in the background while `e2ee_registered_once` is set. Cleared
    /// when the withdraw Subscribe succeeds.
    package var withdrawPending = false
    /// When the last `no_key` / `unknown_kid` re-send was requested (unix seconds): at most one per hour.
    package var lastResendAt: Int64?
    /// A re-send was requested and no Subscribe has carried it yet.
    package var resendPending = false

    package init(registeredOnce: Bool = false, withdrawPending: Bool = false, lastResendAt: Int64? = nil,
                 resendPending: Bool = false) {
        self.registeredOnce = registeredOnce
        self.withdrawPending = withdrawPending
        self.lastResendAt = lastResendAt
        self.resendPending = resendPending
    }

    private enum CodingKeys: String, CodingKey {
        case registeredOnce = "e2ee_registered_once"
        case withdrawPending = "e2ee_withdraw_pending"
        case lastResendAt = "last_resend_at"
        case resendPending = "resend_pending"
    }
}

/// `e2ee-markers.json` in the app's own storage, never in the App Group: only the app reads the markers (the extension
/// never does), and a host that drops `appGroup` later must still read `e2ee_registered_once`, or no withdraw would be
/// sent for a key the server still holds (F9, R9).
package struct E2eeMarkerStore: Sendable {
    package static let fileName = "e2ee-markers.json"
    private static let lockName = "e2ee-markers.lock"
    private let container: ReportContainer

    /// - Parameter container: Its App Group is ignored; its directory override (tests) is kept.
    package init(container: ReportContainer) {
        self.container = container.resolved(appGroup: nil)
    }

    /// The markers, all clear when none were written. `nil` when the file exists and cannot be read now.
    package func read() -> E2eeMarkers? {
        guard let url = fileURL else { return nil }
        return container.withFileLock(named: Self.lockName) { load(url) }
    }

    /// Reads, changes and writes under one lock. Nothing is written (and `false` returned) when the file cannot be
    /// read: writing defaults over unreadable markers would forget `e2ee_registered_once`.
    @discardableResult
    package func update(_ change: (inout E2eeMarkers) -> Void) -> Bool {
        guard let url = fileURL else { return false }
        return container.withFileLock(named: Self.lockName) {
            guard var markers = load(url) else { return false }
            change(&markers)
            guard let data = try? JSONEncoder().encode(markers) else { return false }
            return container.write(data, to: url)
        }
    }

    package func delete() {
        guard let url = fileURL else { return }
        container.withFileLock(named: Self.lockName) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func load(_ url: URL) -> E2eeMarkers? {
        guard FileManager.default.fileExists(atPath: url.path) else { return E2eeMarkers() }
        guard let data = try? Data(contentsOf: url) else { return nil }
        // A damaged marker file reads as clear: the markers only matter for a withdraw, which a later Subscribe redoes.
        return (try? JSONDecoder().decode(E2eeMarkers.self, from: data)) ?? E2eeMarkers()
    }

    private var fileURL: URL? {
        container.directory?.appendingPathComponent(Self.fileName)
    }
}
