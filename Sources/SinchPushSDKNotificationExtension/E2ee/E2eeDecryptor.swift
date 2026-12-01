import Foundation

/// Where a sealed push came from. Only logs read it.
package enum E2eeSource: String, Sendable {
    case apns, fcm, relay, nse
}

/// One private key the device holds (CONTRACT E14, F5). The record carries the app and installation ids because the
/// notification service extension builds the HPKE `info` from them, never from the push (E6).
package struct E2eeKey: Equatable, Sendable {
    /// `SHA-256(public_key)[0:8]`.
    package let kid: Data
    /// 32 raw bytes, X25519.
    package let privateKey: Data
    /// The canonical app id (the Chat JWT `appId` claim, byte-exact, 1-128 bytes, M6).
    package let appId: String
    /// The lowercase canonical installation UUID.
    package let installationId: String

    package init(kid: Data, privateKey: Data, appId: String, installationId: String) {
        self.kid = kid
        self.privateKey = privateKey
        self.appId = appId
        self.installationId = installationId
    }
}

/// The seam to the key store (Keychain or App Group file, N2; a fake in tests). Returns every key the device holds:
/// `pending`, `current` and `previous` (E17 step 5, F5).
package protocol E2eeKeyReader: Sendable {
    func heldKeys() -> [E2eeKey]
    /// The same read, with "cannot be read right now" (before the first unlock) told apart from "holds nothing" (D12). The
    /// default folds the two together, as a reader without that difference has no other answer.
    func heldKeysRead() -> E2eeHeldKeys
}

extension E2eeKeyReader {
    package func heldKeysRead() -> E2eeHeldKeys { .keys(heldKeys()) }
}

/// What reading the keys the device holds found.
package enum E2eeHeldKeys: Equatable, Sendable {
    case keys([E2eeKey])
    /// The store exists and cannot be read now (before the first unlock, protected data unavailable). No evidence that the
    /// server seals to a key this device lacks.
    case unavailable
}

/// A failed open: the code of E17, and whether the cause is transient. `transient` is set when the key store cannot be
/// read right now: the fallback text stays, but that never arms the E17 re-subscribe; only a definite `no_key` or
/// `unknown_kid` does.
package struct E2eeFailure: Error, Equatable, Sendable {
    package let code: E2eeFailureCode
    package let transient: Bool

    package init(_ code: E2eeFailureCode, transient: Bool = false) {
        self.code = code
        self.transient = transient
    }
}

/// The seam to the fetch RPC (`GetSealedMessage`, E13; the NSE adapter and the app adapter come in N3 and N4).
/// Blocking: callers run the open off the scheduler (B1). Returns the binary envelope, or `nil` when the fetch failed.
package protocol SealedMessageFetcher: Sendable {
    func fetchEnvelope(token: String) -> Data?
    /// The same fetch with its end told apart (R11). The default folds a `nil` into `retryable`.
    func fetchOutcome(token: String) -> SealedFetchOutcome
}

extension SealedMessageFetcher {
    package func fetchOutcome(token: String) -> SealedFetchOutcome {
        fetchEnvelope(token: token).map { .envelope($0) } ?? .retryable
    }
}

/// What one fetch came to.
package enum SealedFetchOutcome: Equatable, Sendable {
    case envelope(Data)
    /// Do not try again: `NOT_FOUND` (expired, unknown or malformed token), `RESOURCE_EXHAUSTED`, an answer over the size
    /// cap and any other answer a second try cannot change.
    case terminal
    /// A transport error, a 5xx, `UNAVAILABLE`, `DEADLINE_EXCEEDED`, the budget, a cancel: another try may succeed.
    case retryable
}

/// A successfully opened sealed push.
package struct E2eeOpened: Equatable, Sendable {
    package let content: SealedContent
    package let sid: String
    package let kid: Data
    /// The HPKE encapsulated key: the dedupe key (E16).
    package let enc: Data
    package let sealedAtUnixSeconds: Int64
    /// The `enc` was already in the shared set: a second copy of a message already shown (F8). Always `false` on a
    /// reopen and when the decryptor has no set. The caller decides what to suppress; the open itself succeeded.
    package let duplicate: Bool

    package init(content: SealedContent, sid: String, kid: Data, enc: Data, sealedAtUnixSeconds: Int64,
                 duplicate: Bool) {
        self.content = content
        self.sid = sid
        self.kid = kid
        self.enc = enc
        self.sealedAtUnixSeconds = sealedAtUnixSeconds
        self.duplicate = duplicate
    }
}

/// The one place a sealed push is opened (CONTRACT E4-E7, E17): the notification service extension and the app run
/// the same code. Checks run in the fixed order of E17 and stop at the first failure: text, `ver`, `suite`, length and
/// `sid`, kid, AEAD, proto, staleness. A failure never returns half a message; the caller keeps the fallback.
package struct E2eeDecryptor: Sendable {
    package static let encKey = E2eeLogRedaction.enc
    package static let fetchKey = E2eeLogRedaction.fetch
    package static let kidKey = E2eeLogRedaction.kid
    package static let sidKey = "sinch.push.sid"
    package static let decKey = "sinch.push.dec"
    package static let otpCodeKey = "sinch.push.otp.code"

    private let keys: any E2eeKeyReader
    private let fetcher: (any SealedMessageFetcher)?
    private let encSet: EncSet?
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void

    /// - Parameters:
    ///   - encSet: The shared `enc` set. Written after a successful open, never on a reopen. `nil`: no dedupe.
    ///   - log: Receives one line per open: the source, the outcome, the `sid`. Never a key id, an envelope, a fetch
    ///     token or content (E2, R3-10).
    package init(keys: any E2eeKeyReader, fetcher: (any SealedMessageFetcher)? = nil, encSet: EncSet? = nil,
                 now: @escaping @Sendable () -> Date = { Date() }, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.keys = keys
        self.fetcher = fetcher
        self.encSet = encSet
        self.now = now
        self.log = log
    }

    /// Whether `payload` carries a sealed message: the envelope (`sinch.push.enc`) or a hint to fetch
    /// (`sinch.push.fetch`). A payload without either never touches the decryptor (an old server, E23).
    package static func isSealed(_ payload: [String: String]) -> Bool {
        payload[encKey] != nil || payload[fetchKey] != nil
    }

    /// Opens the sealed message of `payload`.
    ///
    /// An inline `enc` is opened as is; with `fetch` and no `enc` the fetcher gets the token and the envelope it
    /// returns goes through the same checks (E13). A payload with neither is `bad_envelope`: callers test `isSealed`.
    ///
    /// A hint is answered `no_key` before the fetch when the device holds no key (H6): nothing could open the result.
    /// A fetched envelope over `E2eeEnvelope.maxBinaryEnvelopeBytes` is `bad_envelope` before it is parsed (H6).
    ///
    /// - Parameter reopen: The SDK re-reads an envelope it already accepted (R3-7): staleness is skipped, the `enc`
    ///   set is not written and `duplicate` is `false`. A reopen that fails is the caller's fallback copy.
    package func open(source: E2eeSource, payload: [String: String], reopen: Bool = false)
        -> Result<E2eeOpened, E2eeFailureCode> {
        openDetailed(source: source, payload: payload, reopen: reopen).mapError(\.code)
    }

    /// ``open(source:payload:reopen:)`` with the failure's `transient` flag (D12).
    package func openDetailed(source: E2eeSource, payload: [String: String], reopen: Bool = false)
        -> Result<E2eeOpened, E2eeFailure> {
        let parsed: Result<E2eeEnvelope, E2eeFailure>
        var visibleSid: String?
        if let text = payload[Self.encKey] {
            parsed = E2eeEnvelope.parse(text: text).mapError { E2eeFailure($0) }
        } else if let token = payload[Self.fetchKey] {
            visibleSid = Self.loggableSid(payload[Self.sidKey])
            switch Self.hpkeAvailable ? keys.heldKeysRead() : .keys([]) {
            case .unavailable:
                parsed = .failure(E2eeFailure(.noKey, transient: true))
            case .keys(let held) where held.isEmpty:
                parsed = .failure(E2eeFailure(.noKey))
            case .keys:
                if !token.isEmpty, let fetcher, let bytes = fetcher.fetchEnvelope(token: token) {
                    // An empty token is never sent; no fetcher or a failed fetch is `fetch_failed` (E13).
                    parsed = Self.parseFetched(bytes)
                } else {
                    parsed = .failure(E2eeFailure(.fetchFailed))
                }
            }
        } else {
            parsed = .failure(E2eeFailure(.badEnvelope))
        }
        return finish(source: source, parsed: parsed, reopen: reopen, visibleSid: visibleSid)
    }

    /// Opens an envelope the caller already holds as bytes (a fetched envelope read back from the store, R3-8). The
    /// size bound of a fetched envelope applies.
    package func open(source: E2eeSource, envelope bytes: Data, reopen: Bool = false)
        -> Result<E2eeOpened, E2eeFailureCode> {
        finish(source: source, parsed: Self.parseFetched(bytes), reopen: reopen, visibleSid: nil).mapError(\.code)
    }

    private static func parseFetched(_ bytes: Data) -> Result<E2eeEnvelope, E2eeFailure> {
        guard bytes.count <= E2eeEnvelope.maxBinaryEnvelopeBytes else { return .failure(E2eeFailure(.badEnvelope)) }
        return E2eeEnvelope.parse(bytes: bytes).mapError { E2eeFailure($0) }
    }

    /// CryptoKit's HPKE needs iOS 17 / macOS 14; below that nothing can be opened.
    private static var hpkeAvailable: Bool {
        if #available(iOS 17, macOS 14, *) { return true }
        return false
    }

    /// The visible `sinch.push.sid` of a hint, for the log line of a failure that has no parsed envelope. It is not
    /// authenticated, so only a value of the sid alphabet and length is logged.
    private static func loggableSid(_ text: String?) -> String? {
        guard let text, (1...E2eeEnvelope.maxSidLength).contains(text.utf8.count),
              text.utf8.allSatisfy(E2eeEnvelope.isSidCharacter) else { return nil }
        return text
    }

    private func finish(source: E2eeSource, parsed: Result<E2eeEnvelope, E2eeFailure>, reopen: Bool,
                        visibleSid: String?)
        -> Result<E2eeOpened, E2eeFailure> {
        var sid: String? = visibleSid
        let result: Result<E2eeOpened, E2eeFailure>
        switch parsed {
        case .failure(let failure):
            result = .failure(failure)
        case .success(let envelope):
            sid = envelope.sid
            result = openParsed(envelope, reopen: reopen)
        }
        let label = (reopen ? "reopen " : "open ") + source.rawValue
        let sidText = sid.map { " sid=\($0)" } ?? ""
        switch result {
        case .success(let opened):
            log("e2ee \(label) ok\(sidText)\(opened.duplicate ? " duplicate" : "")")
        case .failure(let failure):
            log("e2ee \(label) failed code=\(failure.code.rawValue)\(sidText)")
        }
        return result
    }

    /// Steps 5 to 8 of E17.
    private func openParsed(_ envelope: E2eeEnvelope, reopen: Bool) -> Result<E2eeOpened, E2eeFailure> {
        // Below iOS 17 / macOS 14 there is no HPKE: no key can open anything, so `no_key`, before the store is read (H2).
        guard #available(iOS 17, macOS 14, *) else { return .failure(E2eeFailure(.noKey)) }

        // Step 5: the kid is one of the keys the device holds. A store that cannot be read right now is `no_key` all the same,
        // but transient: it is no evidence that the server seals to a key this device lacks (D12).
        let held: [E2eeKey]
        switch keys.heldKeysRead() {
        case .unavailable: return .failure(E2eeFailure(.noKey, transient: true))
        case .keys(let keys): held = keys
        }
        guard !held.isEmpty else { return .failure(E2eeFailure(.noKey)) }
        guard let key = held.first(where: { $0.kid == envelope.kid }) else { return .failure(E2eeFailure(.unknownKid)) }

        // Step 6: HPKE open over `info` built from the stored ids and the header read from the envelope.
        guard let info = E2eeEnvelope.info(appId: key.appId, installationId: key.installationId,
                                           header: envelope.header),
              let plaintext = try? E2eeHpke.open(privateKey: key.privateKey, enc: envelope.enc,
                                                 ciphertext: envelope.ciphertext, info: info) else {
            return .failure(E2eeFailure(.decryptFailed))
        }

        // Step 7: strict `SealedContent`.
        guard let content = SealedContentDecoder.decode(plaintext) else { return .failure(E2eeFailure(.malformedContent)) }

        // Step 8: staleness. A missing `sealed_at` is 0, which is stale. A reopen skips it (R3-7).
        if !reopen, isStale(sealedAt: content.sealedAtUnixSeconds) { return .failure(E2eeFailure(.stale)) }

        // Written only now, after a whole successful open (F8).
        let duplicate = reopen ? false : !(encSet?.insert(envelope.enc) ?? true)
        return .success(E2eeOpened(content: content, sid: envelope.sid, kid: envelope.kid, enc: envelope.enc,
                                   sealedAtUnixSeconds: content.sealedAtUnixSeconds, duplicate: duplicate))
    }

    /// `now - sealed_at > MAX_ENVELOPE_AGE_SECONDS` in whole seconds (E8). No `Date <=` / `>=` here: early iOS 27.2
    /// betas lack them (`DateComparison.swift`), and integers need neither.
    private func isStale(sealedAt: Int64) -> Bool {
        let seconds = now().timeIntervalSince1970
        guard seconds.isFinite, abs(seconds) < 9e15 else { return true }
        let (age, overflow) = Int64(seconds.rounded(.down)).subtractingReportingOverflow(sealedAt)
        return overflow || age > E2eeEnvelope.maxEnvelopeAgeSeconds
    }

    // MARK: Normalise

    /// The visible keys the content must never override: the ones sinch-push stamps (E11) and the one this code adds.
    private static let visibleOnlyKeys: Set<String> = [
        "owner", "sinch.push.message_id", "sinch.push.subscriber_id", encKey, fetchKey, kidKey, sidKey,
        "sinch.push.e2ee", decKey
    ]

    /// The visible content keys only the `title`, `body` and `image_url` fields of the content may set (H8, K34):
    /// metadata must not fill them, or an empty content field would no longer keep its fallback text. `aps` is the
    /// APNs dictionary the callers keep from the original `userInfo`; a metadata value must never replace it.
    private static let contentOnlyKeys: Set<String> = ["title", "body", "imageUrl", "aps"]

    /// The reserved prefix of the keys the SDK's own envelope handling uses; sealed metadata never sets one (H17).
    package static let reservedKeyPrefix = "sinch.push.env."

    private static func metadataMaySet(_ key: String) -> Bool {
        !visibleOnlyKeys.contains(key) && !contentOnlyKeys.contains(key) && !key.hasPrefix(reservedKeyPrefix)
    }

    /// The key map every caller continues with after an open (CONTRACT E7, E12): the visible map without
    /// `sinch.push.enc`, `fetch` and `kid` (S8), plus `title`, `body` and `imageUrl` when the content has them, plus
    /// `SealedContent.metadata`, plus `sinch.push.dec = "1"` (informational, S7).
    ///
    /// The map is `[String: String]`, the string part of the push only. Callers merge it into the original `userInfo`
    /// (keeping `aps`, `category` and every non-string value) after removing `sinch.push.enc`, `fetch` and `kid` from
    /// that `userInfo`: keys absent from this map are not deleted by the merge itself.
    ///
    /// - An empty `title` or `body` is left out, so the fallback text of that field stays (K34); the same for an
    ///   empty `image_url`.
    /// - A metadata key replaces a visible key of the same name, except `owner`, `sinch.push.message_id`,
    ///   `sinch.push.subscriber_id` and the other keys of `visibleOnlyKeys`, which always come from the visible
    ///   payload (or are ours), `title`, `body`, `imageUrl` and `aps` (`contentOnlyKeys`), which only the content
    ///   fields set, and any key with the reserved `sinch.push.env.` prefix (H17).
    /// - Parameter dropOtpCode: The notification service extension drops `sinch.push.otp.code`, because the system
    ///   persists `userInfo` (n4). The app-side maps keep today's handling.
    package static func normalise(payload: [String: String], opened: E2eeOpened, dropOtpCode: Bool = false)
        -> [String: String] {
        var map = payload
        for key in [encKey, fetchKey, kidKey] { map.removeValue(forKey: key) }
        for (key, value) in opened.content.metadata where metadataMaySet(key) {
            map[key] = value
        }
        if !opened.content.title.isEmpty { map["title"] = opened.content.title }
        if !opened.content.body.isEmpty { map["body"] = opened.content.body }
        if !opened.content.imageURL.isEmpty { map["imageUrl"] = opened.content.imageURL }
        map[decKey] = "1"
        if dropOtpCode { map.removeValue(forKey: otpCodeKey) }
        return map
    }
}
