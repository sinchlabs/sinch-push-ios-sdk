import Foundation

/// A sealed push that could not be opened, pending event 700 (CONTRACT E17, K13).
package struct PendingE2eeFailure: Codable, Equatable, Sendable {
    package let messageId: String
    package let subscriberId: String
    /// The lowercase code of E17 (`decrypt_failed`, `fetch_failed`, ...). Never a key, plaintext or envelope text.
    package let code: String
    package let failedAt: Date
    /// The key store could not be read when the extension ran (D12): the failure is reported, but it never arms the
    /// re-subscribe. Absent in a file an earlier build wrote, which reads as `false`.
    package let transient: Bool
    package let isAppFailure: Bool
    package let ownerStamp: String?

    package init(messageId: String, subscriberId: String, code: String, failedAt: Date, transient: Bool = false,
                 isAppFailure: Bool = false, ownerStamp: String? = nil) {
        self.messageId = messageId
        self.subscriberId = subscriberId
        self.code = code
        self.failedAt = failedAt
        self.transient = transient
        self.isAppFailure = isAppFailure
        self.ownerStamp = ownerStamp
    }

    private enum CodingKeys: String, CodingKey {
        case messageId, subscriberId, code, failedAt, transient, isAppFailure, ownerStamp
    }

    package init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        messageId = try values.decode(String.self, forKey: .messageId)
        subscriberId = try values.decode(String.self, forKey: .subscriberId)
        code = try values.decode(String.self, forKey: .code)
        failedAt = try values.decode(Date.self, forKey: .failedAt)
        transient = try values.decodeIfPresent(Bool.self, forKey: .transient) ?? false
        isAppFailure = try values.decodeIfPresent(Bool.self, forKey: .isAppFailure) ?? false
        ownerStamp = try values.decodeIfPresent(String.self, forKey: .ownerStamp)
    }
}

/// The app and extension share pending failures in the report container. The app stages them as event 700
/// (`E2EE_DECRYPT_FAILED`) after DELIVERED and acknowledges the source only after the outbox saves the event.
package struct PendingE2eeFailureStore: Sendable {
    package static let capacity = 50
    package static let maxAge: TimeInterval = 72 * 60 * 60

    private static let fileName = "pending-e2ee-failures.json"
    private static let lockName = "pending-e2ee-failures.lock"
    private let container: ReportContainer
    private let now: @Sendable () -> Date

    package init(container: ReportContainer, now: @escaping @Sendable () -> Date = { Date() }) {
        self.container = container
        self.now = now
    }

    /// Adds one pending source per report event. Past capacity the oldest goes.
    @discardableResult
    package func append(messageId: String, subscriberId: String, code: String, transient: Bool = false,
                        isAppFailure: Bool = false, ownerStamp: String? = nil) -> Bool {
        guard !messageId.isEmpty else { return false }
        let failure = PendingE2eeFailure(messageId: messageId, subscriberId: subscriberId, code: code,
                                         failedAt: now(), transient: transient,
                                         isAppFailure: isAppFailure, ownerStamp: ownerStamp)
        return withStore { target, url in
            guard var pending = load(url) else { return false }
            if let index = pending.firstIndex(where: { $0.messageId == messageId && $0.subscriberId == subscriberId }) {
                // App failures take precedence over extension failures, including extension no_key in app-only mode.
                guard isAppFailure, !pending[index].isAppFailure || pending[index].ownerStamp != ownerStamp else {
                    return true
                }
                pending.remove(at: index)
            }
            pending.append(failure)
            if pending.count > Self.capacity { pending.removeFirst(pending.count - Self.capacity) }
            return save(pending, to: url, in: target)
        } ?? false
    }

    /// The stored failures, oldest first, removed in the same step.
    package func take() -> [PendingE2eeFailure] {
        withStore { target, url in
            guard let pending = load(url), !pending.isEmpty,
                  save([], to: url, in: target) else { return [] }
            return pending
        } ?? []
    }

    /// Acknowledges sources only after the caller has durably staged their report or decided to discard them.
    /// A failed source write leaves the original file in place, so staging must be idempotent.
    package func removeAcknowledged(_ acknowledge: (PendingE2eeFailure) -> Bool) {
        withStore { target, url in
            guard let pending = load(url), !pending.isEmpty else { return }
            let remaining = pending.filter { !acknowledge($0) }
            if remaining.count != pending.count { _ = save(remaining, to: url, in: target) }
        }
    }

    /// Forgets every entry (logout).
    @discardableResult
    package func removeAll() -> Bool {
        withStore { _, url in
            do {
                try FileManager.default.removeItem(at: url)
                return true
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                return true
            } catch {
                return false
            }
        } ?? false
    }

    @discardableResult
    private func withStore<T>(_ body: (ReportContainer, URL) -> T) -> T? {
        let target = container.frozen()
        guard let url = target.directory?.appendingPathComponent(Self.fileName) else { return nil }
        return target.withExclusiveFileLock(named: Self.lockName) { body(target, url) }
    }

    private func save(_ pending: [PendingE2eeFailure], to url: URL, in container: ReportContainer) -> Bool {
        guard let data = try? JSONEncoder().encode(pending) else { return false }
        return container.write(data, to: url)
    }

    private func load(_ url: URL) -> [PendingE2eeFailure]? {
        do {
            let pending = try JSONDecoder().decode([PendingE2eeFailure].self, from: Data(contentsOf: url))
            let oldest = now().addingTimeInterval(-Self.maxAge)
            return pending.filter { $0.failedAt >= oldest }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        } catch {
            return nil
        }
    }
}
