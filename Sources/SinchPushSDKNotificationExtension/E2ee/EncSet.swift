import Foundation

/// The last 256 `enc` values the device accepted (CONTRACT E16, F8): the 32-byte HPKE encapsulated key is unique per
/// envelope and identical in the relay copy and the APNs copy of one envelope, so a second copy is recognised.
///
/// One file in the App Group container, shared by the notification service extension and the app, and persisted so a
/// restart does not show a message twice. An entry is written only after a successful open (a forged `enc` cannot
/// poison the set; a failed open writes nothing and may report twice, accepted). `sid` is not a dedupe key.
package struct EncSet: Sendable {
    package static let capacity = 256

    private struct Stored: Codable {
        var version = 1
        /// base64url of each `enc`, oldest first.
        var enc: [String]
    }

    private static let fileName = "enc-set.json"
    private static let lockName = "enc-set.lock"
    private let container: ReportContainer

    package init(container: ReportContainer) {
        self.container = container
    }

    /// Whether `enc` is in the set.
    package func contains(_ enc: Data) -> Bool {
        guard container.directory != nil else { return false }
        let text = E2eeBase64URL.encode(enc)
        return container.withFileLock(named: Self.lockName) { load().enc.contains(text) }
    }

    /// Records `enc` after a successful open. `true` when it is new, `false` when the set already had it (a duplicate
    /// copy of a message already shown). Check and write happen under one file lock, so the app and the extension
    /// opening the two copies at once normally see exactly one `true`. `withFileLock` runs the body unlocked when the
    /// lock stays taken past its timeout (200 ms); then both copies may report `true` and both show: accepted, a
    /// duplicate banner is better than a lost one.
    @discardableResult
    package func insert(_ enc: Data) -> Bool {
        guard let url = fileURL else { return true }
        let text = E2eeBase64URL.encode(enc)
        return container.withFileLock(named: Self.lockName) {
            var stored = load()
            guard !stored.enc.contains(text) else { return false }
            stored.enc.append(text)
            if stored.enc.count > Self.capacity { stored.enc.removeFirst(stored.enc.count - Self.capacity) }
            if let data = try? JSONEncoder().encode(stored) { container.write(data, to: url) }
            return true
        }
    }

    /// Forgets every entry (logout wipes the set; the demo lab's "Forget enc set").
    package func removeAll() {
        guard let url = fileURL else { return }
        container.withFileLock(named: Self.lockName) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private var fileURL: URL? {
        container.directory?.appendingPathComponent(Self.fileName)
    }

    private func load() -> Stored {
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return Stored(enc: []) }
        return stored
    }
}
