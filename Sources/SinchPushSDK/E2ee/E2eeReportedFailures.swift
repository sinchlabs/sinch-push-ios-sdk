import Foundation
import os

/// The message IDs whose failure is definitive. The foreground sweep leaves these entries alone.
final class E2eeReportedFailures: @unchecked Sendable {
    static let capacity = 256
    private static let terminalKey = "com.sinch.push.e2ee.terminalFailures"

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Records that the failure of `messageId` is definitive: nothing a later open or fetch does can change it.
    func markTerminal(_ messageId: String) {
        guard !messageId.isEmpty else { return }
        lock.withLock {
            var ids = defaults.stringArray(forKey: Self.terminalKey) ?? []
            guard !ids.contains(messageId) else { return }
            ids.append(messageId)
            if ids.count > Self.capacity { ids.removeFirst(ids.count - Self.capacity) }
            defaults.set(ids, forKey: Self.terminalKey)
        }
    }

    /// The ids of `messageIds` that failed for good.
    func terminal(among messageIds: [String]) -> Set<String> {
        lock.withLock {
            let ids = Set(defaults.stringArray(forKey: Self.terminalKey) ?? [])
            return Set(messageIds.filter { ids.contains($0) })
        }
    }

    func removeAll() {
        lock.withLock {
            defaults.removeObject(forKey: Self.terminalKey)
        }
    }
}
