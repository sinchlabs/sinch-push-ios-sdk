import CryptoKit
import Foundation
import SinchPushSDKNotificationExtension
import os

/// Who the key belongs to: the three values the key record repeats (CONTRACT E14). `appId` is the Chat JWT claim,
/// byte-exact as issued; `userId` is the `uuid` claim of the same token.
struct E2eeIdentity: Equatable, Sendable {
    let appId: String
    let installationId: String
    let userId: String

    /// Lowercase hex `SHA-256(app_id || 0x00 || user_id)` (M7, F5).
    var userHash: String {
        var input = Data(appId.utf8)
        input.append(0x00)
        input.append(Data(userId.utf8))
        return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    /// An identity with every value the record needs: `app_id` 1-128 bytes, a non-empty installation and user id.
    var isUsable: Bool {
        (1...128).contains(appId.utf8.count) && !installationId.isEmpty && !userId.isEmpty
    }
}

/// What a Subscribe carries in field 12 (CONTRACT E15).
enum E2eeSubscribeKey: Equatable, Sendable {
    /// Field 12 absent: the installation registers no key, and nothing changes on the server.
    case none
    /// The `pending` key if there is one, else the `current` one.
    case key(kid: String, publicKey: Data, createdAt: Int64)
    /// Field 12 present with an empty `public_key`: the server deletes the installation's keys.
    case withdraw

    /// The component the Subscribe fingerprint takes: a new kid, or a withdraw, forces a Subscribe. Absent for `.none`,
    /// so a fingerprint without E2EE is the one older SDKs wrote.
    var fingerprintComponent: String? {
        switch self {
        case .none: nil
        case .key(let kid, _, _): "e2ee:\(kid)"
        case .withdraw: "e2ee:withdraw"
        }
    }
}

/// What the key store holds, for `SinchE2ee.status` and the demo's lab.
struct E2eeKeyStatus: Equatable, Sendable {
    var canDecryptInBackground: Bool
    var currentKeyId: String?
    var pendingKeyId: String?
    var previousKeyIds: [String]
    var currentRegisteredAt: Date?
    var registeredOnce: Bool
    var withdrawPending: Bool
}

/// The device key (CONTRACT E14, E15, M7, F5, F9): generation, rotation, grace, withdraw and wipe over one key store.
///
/// - One X25519 key per installation, made at the first Subscribe preparation after identity is set, and registered
///   (field 12) only when the SDK can decrypt in the background (K8, K30). Without that, nothing is generated and field 12
///   is omitted, so `preferred` never seals a push that could only show fallback text.
/// - `pending` is persisted before it is sent; a failed Subscribe changes nothing and retries the same key. A successful
///   Subscribe promotes it: the old `current` becomes `previous`, and its grace (14 days) runs from the new `current`'s
///   `registered_at`.
/// - The last registered key is never deleted, nor is a key a stored entry is still sealed to (R3-7).
/// - An unreadable store never regenerates a key (before the first unlock, a new key would orphan messages in flight);
///   a corrupt one does, and keeps `e2ee_registered_once`.
final class E2eeKeyManager: @unchecked Sendable {
    /// Rotation: the `current` key is replaced once it was registered this long ago (M7).
    static let rotationAge: Int64 = 30 * 24 * 60 * 60
    /// How long a `previous` key stays after its successor was registered (M7).
    static let graceAge: Int64 = 14 * 24 * 60 * 60
    /// At most one `no_key` / `unknown_kid` re-send per hour (E17).
    static let resendInterval: Int64 = 60 * 60

    private let store: any E2eeKeyStorage
    private let markers: E2eeMarkerStore
    private let now: @Sendable () -> Date
    private let canDecryptInBackground: @Sendable () -> Bool
    private let isKidInUse: @Sendable (String) -> Bool
    private let makePrivateKey: @Sendable () -> Data
    private let lock = NSLock()
    /// The demo lab's "Rotate now": the next preparation generates a `pending` key whatever the age. In memory only.
    private var rotationRequested = false

    /// - Parameters:
    ///   - canDecryptInBackground: Whether the SDK opted in and can open sealed pushes on the current OS.
    ///   - isKidInUse: Whether a stored (pending-list) entry is still sealed to the kid; that key is kept.
    ///   - makePrivateKey: The 32 raw bytes of a new key. Tests pin it.
    init(store: any E2eeKeyStorage, markers: E2eeMarkerStore, now: @escaping @Sendable () -> Date = { Date() },
         canDecryptInBackground: @escaping @Sendable () -> Bool,
         isKidInUse: @escaping @Sendable (String) -> Bool = { _ in false },
         makePrivateKey: @escaping @Sendable () -> Data = { Curve25519.KeyAgreement.PrivateKey().rawRepresentation }) {
        self.store = store
        self.markers = markers
        self.now = now
        self.canDecryptInBackground = canDecryptInBackground
        self.isKidInUse = isKidInUse
        self.makePrivateKey = makePrivateKey
    }

    // MARK: Subscribe

    /// The key the next Subscribe carries. Runs at every launch's first Subscribe and before every Subscribe: it
    /// generates, rotates and cleans up, persisting a new key before it is returned (so it is never sent unsaved).
    func prepareSubscribe(identity: E2eeIdentity?, forceRotation: Bool = false) -> E2eeSubscribeKey {
        lock.withLock {
            guard let identity, identity.isUsable, let markerState = markers.read() else { return .none }
            let stored = store.read()
            var records: [E2eeKeyRecord]
            switch stored {
            case .unavailable:
                return .none
            case .absent, .corrupt:
                records = []
            case .records(let keys):
                records = keys
            }

            let hash = identity.userHash
            var changed = false
            if records.contains(where: {
                $0.appId != identity.appId || $0.installationId != identity.installationId || $0.userHash != hash
            }) {
                // Markers belong to the same installation and identity as the keys.
                guard markers.update({ $0 = E2eeMarkers() }) else { return .none }
                store.delete()
                guard case .absent = store.read() else { return .none }
                records = []
                changed = true
            } else {
                if markerState.withdrawPending { return .withdraw }
                if !canDecryptInBackground() {
                    // A persisted pending key may have reached the server before its acknowledgement was recorded.
                    guard markerState.registeredOnce || !records.isEmpty,
                          markers.update({ $0.withdrawPending = true }) else { return .none }
                    return .withdraw
                }
            }
            guard canDecryptInBackground() else { return .none }
            let forceRotation = forceRotation || rotationRequested
            if cleanUp(&records) { changed = true }

            let nowSeconds = Int64(now().timeIntervalSince1970)
            let hasPending = records.contains { $0.state == .pending }
            let current = records.first { $0.state == .current }
            if !hasPending {
                if let current {
                    let registered = current.registeredAt ?? nowSeconds
                    // A clock that jumped backwards never rotates.
                    let due = nowSeconds >= registered && nowSeconds - registered >= Self.rotationAge
                    if due || forceRotation {
                        records.append(generate(identity: identity, now: nowSeconds))
                        changed = true
                    }
                } else {
                    records.append(generate(identity: identity, now: nowSeconds))
                    changed = true
                }
            }
            // Persisted first, then sent. A store that cannot be written sends nothing.
            if changed, !store.write(records) { return .none }
            if !hasPending { rotationRequested = false }
            guard let carried = records.first(where: { $0.state == .pending }) ?? current,
                  let publicKey = Self.publicKey(ofPrivateKey: carried.sk) else { return .none }
            return .key(kid: carried.kid, publicKey: publicKey, createdAt: carried.createdAt)
        }
    }

    /// The Subscribe that carried `sent` succeeded. A `pending` key becomes `current` (`registered_at = now`), the former
    /// `current` becomes `previous`. A withdraw wipes the keys and clears both markers.
    @discardableResult
    func subscribeSucceeded(_ sent: E2eeSubscribeKey, fulfilledResend: Bool = false) -> Bool {
        lock.withLock {
            switch sent {
            case .none:
                return true
            case .withdraw:
                store.delete()
                guard case .absent = store.read() else { return false }
                return markers.update {
                    $0.registeredOnce = false
                    $0.withdrawPending = false
                    $0.resendPending = false
                }
            case .key(let kid, _, _):
                guard case .records(var records) = store.read(),
                      let sentRecord = records.first(where: { $0.kid == kid }),
                      sentRecord.state != .previous else { return false }
                if sentRecord.state == .pending {
                    // Remove old records before resolving the position of the pending key.
                    records.removeAll { $0.state == .previous && !isKidInUse($0.kid) }
                    guard let pending = records.firstIndex(where: { $0.kid == kid && $0.state == .pending }) else {
                        return false
                    }
                    for position in records.indices where records[position].state == .current {
                        records[position].state = .previous
                    }
                    records[pending].state = .current
                    records[pending].registeredAt = Int64(now().timeIntervalSince1970)
                    _ = cleanUp(&records)
                    guard store.write(records) else { return false }
                }
                if let state = markers.read(), state.registeredOnce, !fulfilledResend { return true }
                return markers.update {
                    $0.registeredOnce = true
                    if fulfilledResend { $0.resendPending = false }
                }
            }
        }
    }

    // MARK: Re-send

    /// A `no_key` or `unknown_kid` failure may mean the server lost the key: asks for a Subscribe that bypasses the
    /// fingerprint, at most once per hour (E17). `false` when throttled or when nothing could be registered anyway.
    /// - Parameter transient: The failure came from a key store that could not be read right now (D12): that is no evidence
    ///   that the server lost the key, so it never arms the re-send.
    @discardableResult
    func requestResend(after code: E2eeFailureCode, transient: Bool = false) -> Bool {
        guard !transient, code == .noKey || code == .unknownKid else { return false }
        return lock.withLock {
            guard canDecryptInBackground(), let state = markers.read() else { return false }
            let nowSeconds = Int64(now().timeIntervalSince1970)
            if let last = state.lastResendAt, nowSeconds >= last, nowSeconds - last < Self.resendInterval { return false }
            return markers.update { $0.resendPending = true; $0.lastResendAt = nowSeconds }
        }
    }

    /// Whether a re-send was requested and no Subscribe took it yet.
    var hasResendRequest: Bool {
        lock.withLock { markers.read()?.resendPending == true }
    }

    // MARK: Wipe, status

    /// Deletes the key record and both markers (`removeIdentity`). The server deletes the keys on Unsubscribe, so no
    /// withdraw is sent for a logout.
    @discardableResult
    func wipe() -> Bool {
        lock.withLock {
            rotationRequested = false
            store.delete()
            guard case .absent = store.read() else { return false }
            markers.delete()
            guard let state = markers.read() else { return false }
            return !state.registeredOnce && !state.withdrawPending && !state.resendPending && state.lastResendAt == nil
        }
    }

    /// The next Subscribe preparation rotates the key at once (the demo's lab).
    func requestRotation() {
        lock.withLock { rotationRequested = true }
    }

    /// Asks for a Subscribe that bypasses the fingerprint (the demo's lab "Resubscribe").
    func forceNextSubscribe() {
        lock.withLock { _ = markers.update { $0.resendPending = true } }
    }

    /// Sets `e2ee_withdraw_pending` as if the capability had been lost, for the demo's lab.
    func markWithdrawPending() {
        lock.withLock { _ = markers.update { $0.withdrawPending = true } }
    }

    var status: E2eeKeyStatus {
        lock.withLock {
            var status = E2eeKeyStatus(canDecryptInBackground: canDecryptInBackground(), previousKeyIds: [],
                                       registeredOnce: false, withdrawPending: false)
            if let state = markers.read() {
                status.registeredOnce = state.registeredOnce
                status.withdrawPending = state.withdrawPending
            }
            if case .records(let records) = store.read() {
                status.currentKeyId = records.first { $0.state == .current }?.kid
                status.pendingKeyId = records.first { $0.state == .pending }?.kid
                status.previousKeyIds = records.filter { $0.state == .previous }.map(\.kid)
                status.currentRegisteredAt = records.first { $0.state == .current }?.registeredAt
                    .map { Date(timeIntervalSince1970: TimeInterval($0)) }
            }
            return status
        }
    }

    // MARK: Internals

    /// Drops a `previous` key whose grace ended (14 days from the `current` key's `registered_at`) and that no stored entry
    /// needs. `current` is never deleted by age, and a `pending` key never counts as "the last key". Returns whether it
    /// removed something.
    private func cleanUp(_ records: inout [E2eeKeyRecord]) -> Bool {
        guard let registered = records.first(where: { $0.state == .current })?.registeredAt else { return false }
        let nowSeconds = Int64(now().timeIntervalSince1970)
        let before = records.count
        records.removeAll {
            $0.state == .previous && nowSeconds >= registered && nowSeconds - registered >= Self.graceAge && !isKidInUse($0.kid)
        }
        return records.count != before
    }

    private func generate(identity: E2eeIdentity, now: Int64) -> E2eeKeyRecord {
        let privateKey = makePrivateKey()
        let publicKey = Self.publicKey(ofPrivateKey: privateKey) ?? Data()
        return E2eeKeyRecord(kid: Self.keyId(publicKey: publicKey), sk: privateKey, state: .pending, createdAt: now,
                             registeredAt: nil, appId: identity.appId, installationId: identity.installationId,
                             userHash: identity.userHash)
    }

    /// The X25519 public key of a private key, `nil` when the bytes are not a key.
    static func publicKey(ofPrivateKey privateKey: Data) -> Data? {
        (try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey))?.publicKey.rawRepresentation
    }

    /// `base64url(SHA-256(public_key)[0:8])`, 11 characters, no padding (E15).
    static func keyId(publicKey: Data) -> String {
        E2eeBase64URL.encode(Data(SHA256.hash(data: publicKey).prefix(E2eeEnvelope.kidLength)))
    }
}
