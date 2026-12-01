import Foundation

/// The binary envelopes a hint's fetch returned, keyed by message id (CONTRACT R3-8), and the fetch tokens of the hints
/// not fetched yet (R10). Ciphertext only, in files of the App Group, so a 32 KB blob is not rewritten into the
/// `UserDefaults` pending array on every update, and no fetch token (a bearer credential while the message is stored)
/// sits in `UserDefaults`. Reading a hint entry of the pending list looks its envelope up here.
///
/// Three files under one lock: the envelopes (large), a kid index (small: which key each envelope is sealed to, so the
/// key manager's "is this key still needed" question never decodes the envelopes, R7) and the tokens. All are excluded
/// from backup.
///
/// Capped like the pending store (200, oldest first); an entry also leaves when its pending entry does
/// (``retain(only:)``).
package struct FetchedEnvelopeStore: Sendable {
    package static let capacity = 200

    private struct Entry: Codable {
        var id: String
        var envelope: Data
    }

    private struct Stored: Codable {
        var version = 1
        var entries: [Entry]
    }

    /// Message id to kid text, small.
    private struct KidIndex: Codable {
        var version = 1
        var kids: [String: String] = [:]
    }

    /// Message id to fetch token, for hints whose envelope was not fetched.
    private struct TokenMap: Codable {
        var version = 1
        var tokens: [String: String] = [:]
    }

    private static let fileName = "fetched-envelopes.json"
    private static let kidFileName = "fetched-envelope-kids.json"
    private static let tokenFileName = "fetch-tokens.json"
    private static let lockName = "fetched-envelopes.lock"
    /// Hints waiting for a fetch are bounded like the pending list.
    private static let tokenCapacity = 200
    private let container: ReportContainer

    package init(container: ReportContainer) {
        self.container = container
    }

    /// Stores `envelope` for `messageId`, replacing an earlier one. The hint's token is no longer needed.
    package func put(messageId: String, envelope: Data) {
        guard !messageId.isEmpty, let url = fileURL else { return }
        container.withFileLock(named: Self.lockName) {
            var stored = load()
            stored.entries.removeAll { $0.id == messageId }
            stored.entries.append(Entry(id: messageId, envelope: envelope))
            if stored.entries.count > Self.capacity { stored.entries.removeFirst(stored.entries.count - Self.capacity) }
            save(stored, to: url)

            var index = loadKids()
            if case .success(let parsed) = E2eeEnvelope.parse(bytes: envelope) {
                index.kids[messageId] = E2eeBase64URL.encode(parsed.kid)
            } else {
                index.kids.removeValue(forKey: messageId)
            }
            let kept = Set(stored.entries.map(\.id))
            index.kids = index.kids.filter { kept.contains($0.key) }
            saveKids(index)

            var tokens = loadTokens()
            if tokens.tokens.removeValue(forKey: messageId) != nil { saveTokens(tokens) }
        }
    }

    package func envelope(for messageId: String) -> Data? {
        guard fileURL != nil else { return nil }
        return container.withFileLock(named: Self.lockName) { load().entries.first { $0.id == messageId }?.envelope }
    }

    /// The envelopes of `ids`, read once: the file is decoded one time however many ids are asked for.
    package func envelopes(for ids: Set<String>) -> [String: Data] {
        guard fileURL != nil, !ids.isEmpty else { return [:] }
        return container.withFileLock(named: Self.lockName) {
            var found: [String: Data] = [:]
            for entry in load().entries where ids.contains(entry.id) { found[entry.id] = entry.envelope }
            return found
        }
    }

    /// The key (kid text) each stored envelope is sealed to, by message id. Reads the small index only (R7).
    package func kids() -> [String: String] {
        guard fileURL != nil else { return [:] }
        return container.withFileLock(named: Self.lockName) { loadKids().kids }
    }

    /// Keeps the fetch token of a hint that has not been fetched, until its envelope or its pending entry is gone.
    package func putToken(messageId: String, token: String) {
        guard !messageId.isEmpty, !token.isEmpty, fileURL != nil else { return }
        container.withFileLock(named: Self.lockName) {
            var map = loadTokens()
            map.tokens[messageId] = token
            if map.tokens.count > Self.tokenCapacity {
                // A dictionary has no order: drop arbitrary ones past the cap; the pending list prunes the rest.
                for key in map.tokens.keys.sorted().prefix(map.tokens.count - Self.tokenCapacity) where key != messageId {
                    map.tokens.removeValue(forKey: key)
                }
            }
            saveTokens(map)
        }
    }

    /// The token of one hint. The app's retry reads them all with ``tokens()``; this is the single lookup.
    package func token(for messageId: String) -> String? {
        guard fileURL != nil else { return nil }
        return container.withFileLock(named: Self.lockName) { loadTokens().tokens[messageId] }
    }

    /// Every fetch token waiting for a fetch, by message id: the hints stored without an envelope. One read of the small
    /// token file.
    package func tokens() -> [String: String] {
        guard fileURL != nil else { return [:] }
        return container.withFileLock(named: Self.lockName) { loadTokens().tokens }
    }

    /// Forgets the token of `messageId`: its fetch ended for good (`NOT_FOUND`, over the size cap).
    package func removeToken(messageId: String) {
        guard fileURL != nil else { return }
        container.withFileLock(named: Self.lockName) {
            var map = loadTokens()
            if map.tokens.removeValue(forKey: messageId) != nil { saveTokens(map) }
        }
    }

    /// Drops every entry whose message id is not in `ids`: the pending store dropped that message.
    package func retain(only ids: Set<String>) {
        guard let url = fileURL else { return }
        container.withFileLock(named: Self.lockName) {
            if FileManager.default.fileExists(atPath: url.path) {
                var stored = load()
                let before = stored.entries.count
                stored.entries.removeAll { !ids.contains($0.id) }
                if stored.entries.count != before { save(stored, to: url) }
            }
            var index = loadKids()
            let kidsBefore = index.kids.count
            index.kids = index.kids.filter { ids.contains($0.key) }
            if index.kids.count != kidsBefore { saveKids(index) }
            var map = loadTokens()
            let tokensBefore = map.tokens.count
            map.tokens = map.tokens.filter { ids.contains($0.key) }
            if map.tokens.count != tokensBefore { saveTokens(map) }
        }
    }

    /// The message ids that have an envelope.
    package var messageIds: [String] {
        guard fileURL != nil else { return [] }
        return container.withFileLock(named: Self.lockName) { load().entries.map(\.id) }
    }

    package func removeAll() {
        guard let url = fileURL else { return }
        container.withFileLock(named: Self.lockName) {
            try? FileManager.default.removeItem(at: url)
            if let kids = sibling(Self.kidFileName) { try? FileManager.default.removeItem(at: kids) }
            if let tokens = sibling(Self.tokenFileName) { try? FileManager.default.removeItem(at: tokens) }
        }
    }

    private var fileURL: URL? {
        sibling(Self.fileName)
    }

    private func sibling(_ name: String) -> URL? {
        container.directory?.appendingPathComponent(name)
    }

    private func save(_ stored: Stored, to url: URL) {
        guard let data = try? JSONEncoder().encode(stored) else { return }
        container.write(data, to: url)
    }

    private func load() -> Stored {
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return Stored(entries: []) }
        return stored
    }

    private func loadKids() -> KidIndex {
        guard let url = sibling(Self.kidFileName), let data = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode(KidIndex.self, from: data) else { return KidIndex() }
        return index
    }

    private func saveKids(_ index: KidIndex) {
        guard let url = sibling(Self.kidFileName), let data = try? JSONEncoder().encode(index) else { return }
        container.write(data, to: url)
    }

    private func loadTokens() -> TokenMap {
        guard let url = sibling(Self.tokenFileName), let data = try? Data(contentsOf: url),
              let map = try? JSONDecoder().decode(TokenMap.self, from: data) else { return TokenMap() }
        return map
    }

    private func saveTokens(_ map: TokenMap) {
        guard let url = sibling(Self.tokenFileName), let data = try? JSONEncoder().encode(map) else { return }
        container.write(data, to: url)
    }
}
