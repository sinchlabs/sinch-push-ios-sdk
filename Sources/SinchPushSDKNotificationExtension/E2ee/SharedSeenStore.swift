import Foundation

/// Which channel marked a message id in the shared seen set.
package enum SeenChannel: String, Codable, Sendable {
    /// The notification service extension marked it after a successful open (F8). The app's own handlers for that same
    /// push treat such a mark like their in-process APNs mark: the push stays `.present`, instead of being taken for a
    /// copy another channel delivered (F21).
    case apns
}

/// The message-id seen set in one App Group file, read and written by the notification service extension and the app
/// (CONTRACT F8, F21). The relay's `markSeen` sees the extension's marks and drops its copy as today.
///
/// Check and write happen under one file lock. Ids are oldest first; past `capacity` the oldest go. The first mark of an
/// id wins: a later mark neither changes its channel nor moves it.
package struct SharedSeenStore: Sendable {
    package static let capacity = 2000

    package struct Entry: Codable, Equatable, Sendable {
        package var id: String
        package var channel: SeenChannel?
    }

    private struct Stored: Codable {
        var version = 1
        /// Older files and files written by the extension before the app starts have no migration mark.
        var legacyMigrated: Bool?
        var entries: [Entry]
    }

    private static let fileName = "seen-message-ids.json"
    private static let lockName = "seen-message-ids.lock"
    private let container: ReportContainer

    package init(container: ReportContainer) {
        self.container = container
    }

    package func frozen() -> SharedSeenStore {
        SharedSeenStore(container: container.frozen())
    }

    /// Whether the set lives in the App Group, where the extension sees it. Without an App Group the app keeps its
    /// own set in `UserDefaults`.
    package var isAvailable: Bool { container.isShared }

    package var appGroup: String? { container.appGroup }

    /// Records `id`. `true` when it is new, `false` when the set had it. A set that exists and cannot be read now (before
    /// the first unlock, a damaged file) is not written over: the id counts as new and nothing is stored. A file that reads but does not decode is replaced (R14).
    @discardableResult
    package func markSeen(_ id: String, channel: SeenChannel? = nil) -> Bool {
        let container = container.frozen()
        guard !id.isEmpty, let url = container.directory?.appendingPathComponent(Self.fileName) else { return false }
        return container.withExclusiveFileLock(named: Self.lockName) {
            guard var stored = load(from: url) else { return true }
            guard !stored.entries.contains(where: { $0.id == id }) else { return false }
            stored.entries.append(Entry(id: id, channel: channel))
            trim(&stored)
            save(stored, to: url)
            return true
        } ?? true
    }

    package func contains(_ id: String) -> Bool {
        entry(for: id) != nil
    }

    /// The channel that marked `id` first, `nil` when it is unmarked or was marked without one.
    package func channel(of id: String) -> SeenChannel? {
        entry(for: id)?.channel
    }

    /// Oldest first.
    package var ids: [String] {
        let container = container.frozen()
        guard let url = container.directory?.appendingPathComponent(Self.fileName) else { return [] }
        return container.withFileLock(named: Self.lockName) { load(from: url)?.entries.map(\.id) ?? [] }
    }

    /// Merges the app's legacy ids before the newer file entries under the same lock as extension writes.
    /// Existing entries keep their order and channel. The migration mark is committed with the entries.
    package func migrateLegacy(_ ids: @autoclosure () -> [String]) -> Bool {
        let container = container.frozen()
        guard let url = container.directory?.appendingPathComponent(Self.fileName) else { return false }
        return container.withExclusiveFileLock(named: Self.lockName) {
            guard var stored = load(from: url) else { return false }
            guard stored.legacyMigrated != true else { return true }
            var included = Set(stored.entries.map(\.id))
            let legacy = ids().filter { !$0.isEmpty && included.insert($0).inserted }
            stored.entries.insert(contentsOf: legacy.map { Entry(id: $0, channel: nil) }, at: 0)
            stored.legacyMigrated = true
            trim(&stored)
            return save(stored, to: url)
        } ?? false
    }

    /// Drops the entries the extension marked (logout, F21). The ids the app marked stay.
    package func removeExtensionMarks() {
        let container = container.frozen()
        guard let url = container.directory?.appendingPathComponent(Self.fileName) else { return }
        _ = container.withExclusiveFileLock(named: Self.lockName) {
            guard FileManager.default.fileExists(atPath: url.path), var stored = load(from: url) else { return }
            stored.entries.removeAll { $0.channel == .apns }
            save(stored, to: url)
        }
    }

    private func entry(for id: String) -> Entry? {
        let container = container.frozen()
        guard let url = container.directory?.appendingPathComponent(Self.fileName) else { return nil }
        return container.withFileLock(named: Self.lockName) { load(from: url)?.entries.first { $0.id == id } }
    }

    private func trim(_ stored: inout Stored) {
        if stored.entries.count > Self.capacity { stored.entries.removeFirst(stored.entries.count - Self.capacity) }
    }

    @discardableResult
    private func save(_ stored: Stored, to url: URL) -> Bool {
        guard let data = try? JSONEncoder().encode(stored) else { return false }
        return container.write(data, to: url)
    }

    /// An empty set when there is no file; `nil` only when the file exists and cannot be read (locked, before the first
    /// unlock). A file that reads but does not decode is damaged for good: it counts as empty, so the next write replaces
    /// it and dedupe works again (R14).
    private func load(from url: URL) -> Stored? {
        guard FileManager.default.fileExists(atPath: url.path) else { return Stored(entries: []) }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONDecoder().decode(Stored.self, from: data)) ?? Stored(entries: [])
    }
}
