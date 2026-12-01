import Foundation

/// Serializes a sealed notification handoff with activation or retirement of the app's owner.
package struct NotificationOwnerLease: Sendable {
    package static let stampKey = E2eeDecryptor.reservedKeyPrefix + "notification_owner"
    private static let fileName = "notification-owner-lease"
    private static let lockName = "notification-owner-lease.lock"
    private let container: ReportContainer

    package init(container: ReportContainer) {
        self.container = container
    }

    /// An empty file revokes the existing lease. Publishing and revoking use the same lock as the handoff.
    @discardableResult
    package func publish(_ stamp: String?) -> Bool {
        let container = container.frozen()
        guard container.isShared, let url = container.directory?.appendingPathComponent(Self.fileName) else { return false }
        let bytes = Data((stamp ?? "").utf8)
        return container.withExclusiveFileLock(named: Self.lockName) {
            container.write(bytes, to: url)
        } ?? false
    }

    package func read() -> String? {
        let container = container.frozen()
        guard container.isShared, let url = container.directory?.appendingPathComponent(Self.fileName) else { return nil }
        return container.withExclusiveFileLock(named: Self.lockName) {
            Self.read(from: url)
        } ?? nil
    }

    @discardableResult
    package func performIfCurrent(_ stamp: String, _ work: () -> Void) -> Bool {
        let container = container.frozen()
        guard container.isShared, let url = container.directory?.appendingPathComponent(Self.fileName) else { return false }
        return container.withExclusiveFileLock(named: Self.lockName) {
            guard Self.read(from: url) == stamp else { return false }
            work()
            return true
        } ?? false
    }

    private static func read(from url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
