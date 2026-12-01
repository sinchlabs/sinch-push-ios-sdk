import Foundation
import SinchPushSDKNotificationExtension
import os

enum DeliveryReportEvent: String, Codable, Equatable, Sendable {
    case delivered
    case e2eeDecryptFailed
}

/// One APNs event waiting to be reported to sinch-push.
struct DeliveryReport: Codable, Equatable, Sendable {
    /// The message the push carried.
    let messageID: String
    /// The subscriber the push was addressed to.
    let subscriberID: String
    /// When the delivery was queued, in milliseconds since the Unix epoch.
    let enqueuedAtMs: Int64
    /// Set while a background upload carries the delivery: the normal flush leaves it alone until then (milliseconds
    /// since the Unix epoch). Absent in deliveries persisted before the uploads existed.
    var inFlightUntilMs: Int64?
    /// Older outboxes stored only delivery events.
    private let event: DeliveryReportEvent?
    var eventKind: DeliveryReportEvent { event ?? .delivered }

    init(messageID: String, subscriberID: String, enqueuedAtMs: Int64, inFlightUntilMs: Int64? = nil,
         event: DeliveryReportEvent? = nil) {
        self.messageID = messageID
        self.subscriberID = subscriberID
        self.enqueuedAtMs = enqueuedAtMs
        self.inFlightUntilMs = inFlightUntilMs
        self.event = event
    }

    /// Whether two deliveries are the same one.
    func isSameDelivery(as other: DeliveryReport) -> Bool {
        matchesMessage(of: other) && eventKind == other.eventKind
    }

    func matchesMessage(of other: DeliveryReport) -> Bool {
        messageID == other.messageID && subscriberID == other.subscriberID
    }
}

/// The server identifies report events by message, subscriber and event type.
struct DeliveryReportID: Codable, Equatable, Sendable {
    let messageID: String
    let subscriberID: String
    let event: DeliveryReportEvent

    init(_ report: DeliveryReport) {
        messageID = report.messageID
        subscriberID = report.subscriberID
        event = report.eventKind
    }
}

struct DeliveryReportSnapshot: Codable, Sendable {
    var reports: [DeliveryReport] = []
    var stagedFailures: [DeliveryReportID] = []
    var owner: String?
}

protocol DeliveryReportStore: AnyObject, Sendable {
    func loadSnapshot() -> DeliveryReportSnapshot?
    func saveSnapshot(_ snapshot: DeliveryReportSnapshot) -> Bool
}

extension DeliveryReportStore {
    func loadDeliveryReports() -> [DeliveryReport] { loadSnapshot()?.reports ?? [] }

    @discardableResult
    func saveDeliveryReports(_ reports: [DeliveryReport]) -> Bool {
        saveSnapshot(DeliveryReportSnapshot(reports: reports))
    }
}

/// Saves the queue and the receipts for extension handoffs in the same atomic write.
final class FileDeliveryReportStore: DeliveryReportStore, @unchecked Sendable {
    private static let legacyKey = "com.sinch.push.deliveryReports.outbox"
    private let container: ReportContainer
    private let defaults: UserDefaults

    init(container: ReportContainer = ReportContainer(), defaults: UserDefaults = .standard) {
        self.container = container
        self.defaults = defaults
    }

    private var fileURL: URL? { container.directory?.appendingPathComponent("delivery-report-outbox.json") }

    func loadSnapshot() -> DeliveryReportSnapshot? {
        guard let fileURL else { return nil }
        do {
            return try JSONDecoder().decode(DeliveryReportSnapshot.self, from: Data(contentsOf: fileURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            let legacy = defaults.data(forKey: Self.legacyKey).flatMap {
                try? JSONDecoder().decode([DeliveryReport].self, from: $0)
            }
            return DeliveryReportSnapshot(reports: legacy ?? [])
        } catch {
            return nil
        }
    }

    func saveSnapshot(_ snapshot: DeliveryReportSnapshot) -> Bool {
        guard let fileURL, let data = try? JSONEncoder().encode(snapshot),
              container.write(data, to: fileURL) else { return false }
        defaults.removeObject(forKey: Self.legacyKey)
        return true
    }
}

/// The APNs deliveries waiting to be reported to sinch-push.
///
/// A delivery is keyed by the message and the subscriber, so one delivery is reported
/// once. The outbox is bounded, and persisted before an enqueue returns, so a delivery
/// survives a restart.
///
/// Thread-safe: the APNs callbacks run on whatever queue UIKit picks.
final class DeliveryReportOutbox: Sendable {
    /// The most deliveries the outbox holds. The oldest is dropped when it is full.
    static let capacity = 500

    /// How long a delivery stays out of the normal flush while a background upload carries it: as long as the
    /// system keeps trying the upload, which then fails and hands the delivery back.
    static let inFlightDurationMs = Int64(BackgroundReportUploader.resourceTimeout * 1000)

    /// How long a delivery is kept before it is dropped at flush time.
    static let ttlMs: Int64 = 72 * 60 * 60 * 1000

    private let store: DeliveryReportStore
    private let state = OSAllocatedUnfairLock<DeliveryReportSnapshot?>(initialState: nil)

    init(store: DeliveryReportStore) {
        self.store = store
    }

    /// Claims the queue before opening a reporting session. Queues from another owner are retired atomically.
    func bindOwner(_ owner: String, acceptsLegacyQueue: Bool) -> Bool {
        state.withLock { state in
            guard let current = load(&state) else { return false }
            if current.owner == owner { return true }
            var next = current.owner == nil && acceptsLegacyQueue ? current : DeliveryReportSnapshot()
            next.owner = owner
            return save(next, to: &state)
        }
    }

    /// Queues a delivery. Returns whether it was newly persisted.
    @discardableResult
    func enqueue(messageID: String, subscriberID: String, enqueuedAtMs: Int64) -> Bool {
        let delivery = DeliveryReport(messageID: messageID, subscriberID: subscriberID, enqueuedAtMs: enqueuedAtMs)
        return state.withLock { state in
            guard var next = load(&state), append(delivery, to: &next) else { return false }
            return save(next, to: &state)
        }
    }

    /// Returns true once this event is durably staged, including a retry after the queue has already sent it.
    @discardableResult
    func enqueueFailure(messageID: String, subscriberID: String, enqueuedAtMs: Int64,
                        deliveryAccepted: Bool, owner: String? = nil) -> Bool {
        let failure = DeliveryReport(messageID: messageID, subscriberID: subscriberID, enqueuedAtMs: enqueuedAtMs,
                                     event: .e2eeDecryptFailed)
        return state.withLock { state in
            guard var next = load(&state), owner == nil || owner == next.owner else { return false }
            let id = DeliveryReportID(failure)
            if next.stagedFailures.contains(id) { return true }
            if !next.reports.contains(where: { $0.isSameDelivery(as: failure) }) {
                if !deliveryAccepted {
                    _ = append(DeliveryReport(messageID: messageID, subscriberID: subscriberID,
                                              enqueuedAtMs: enqueuedAtMs), to: &next)
                }
                _ = append(failure, to: &next)
            }
            next.stagedFailures.append(id)
            if next.stagedFailures.count > Self.capacity * 2 {
                next.stagedFailures.removeFirst(next.stagedFailures.count - Self.capacity * 2)
            }
            return save(next, to: &state)
        }
    }

    func containsDelivery(messageID: String, subscriberID: String) -> Bool {
        let delivery = DeliveryReport(messageID: messageID, subscriberID: subscriberID, enqueuedAtMs: 0)
        return state.withLock { state in
            load(&state)?.reports.contains { $0.isSameDelivery(as: delivery) } ?? false
        }
    }

    private func append(_ report: DeliveryReport, to snapshot: inout DeliveryReportSnapshot) -> Bool {
        guard !snapshot.reports.contains(where: { $0.isSameDelivery(as: report) }) else { return false }
        // Keep the delivery prerequisite when appending its failure at capacity.
        if snapshot.reports.count >= Self.capacity,
           let index = snapshot.reports.firstIndex(where: { !$0.matchesMessage(of: report) }) {
            let dropped = snapshot.reports.remove(at: index)
            if dropped.eventKind == .delivered {
                snapshot.reports.removeAll { $0.matchesMessage(of: dropped) }
            }
        }
        snapshot.reports.append(report)
        return true
    }

    /// Failure events wait until the corresponding delivery is accepted, including when a background upload owns it.
    func nextBatch(nowMs: Int64, limit: Int, deliveriesOnly: Bool = false) -> [DeliveryReport] {
        state.withLock { state in
            guard var snapshot = load(&state) else { return [] }
            let expired = snapshot.reports.filter { nowMs - $0.enqueuedAtMs > Self.ttlMs }
            if !expired.isEmpty {
                snapshot.reports.removeAll { report in
                    expired.contains {
                        $0.isSameDelivery(as: report) || ($0.eventKind == .delivered && $0.matchesMessage(of: report))
                    }
                }
                guard save(snapshot, to: &state) else { return [] }
            }
            let deliveries = Set(snapshot.reports.lazy.filter { $0.eventKind == .delivered }.map {
                ReportedDelivery(messageID: $0.messageID, subscriberID: $0.subscriberID)
            })
            let ready = snapshot.reports.filter { report in
                guard (report.inFlightUntilMs ?? 0) <= nowMs else { return false }
                if report.eventKind == .delivered { return true }
                let identity = ReportedDelivery(messageID: report.messageID, subscriberID: report.subscriberID)
                return !deliveriesOnly && !deliveries.contains(identity)
            }
            // One event kind per request. A rejection of 700 cannot discard unrelated deliveries.
            guard let kind = ready.first?.eventKind else { return [] }
            return Array(ready.lazy.filter { $0.eventKind == kind }.prefix(limit))
        }
    }

    /// Marks the deliveries as carried by a background upload.
    @discardableResult
    func markInFlight(_ reports: [DeliveryReport], untilMs: Int64) -> Bool {
        setInFlight(untilMs, for: reports)
    }

    /// Hands the deliveries back to the normal flush, as their upload failed.
    func clearInFlight(_ reports: [DeliveryReport]) {
        _ = setInFlight(nil, for: reports)
    }

    /// Whether a background upload carries the delivery.
    func isInFlight(_ report: DeliveryReport, nowMs: Int64) -> Bool {
        state.withLock { state in
            load(&state)?.reports.contains {
                $0.isSameDelivery(as: report) && ($0.inFlightUntilMs ?? 0) > nowMs
            } ?? false
        }
    }

    private func setInFlight(_ untilMs: Int64?, for reports: [DeliveryReport]) -> Bool {
        guard !reports.isEmpty else { return true }
        return state.withLock { state in
            guard var next = load(&state) else { return false }
            for index in next.reports.indices where reports.contains(where: { $0.isSameDelivery(as: next.reports[index]) }) {
                next.reports[index].inFlightUntilMs = untilMs
            }
            return save(next, to: &state)
        }
    }

    /// Removes the deliveries the server accepted.
    @discardableResult
    func remove(_ reports: [DeliveryReport], includingDependentFailures: Bool = false) -> Bool {
        guard !reports.isEmpty else { return true }
        return state.withLock { state in
            guard var next = load(&state) else { return false }
            next.reports.removeAll { report in
                reports.contains {
                    $0.isSameDelivery(as: report)
                        || (includingDependentFailures && $0.eventKind == .delivered && $0.matchesMessage(of: report))
                }
            }
            return save(next, to: &state)
        }
    }

    /// Drops the queue and its receipts.
    @discardableResult
    func clear() -> Bool {
        state.withLock { state in save(DeliveryReportSnapshot(), to: &state) }
    }

    var hasPendingE2eeFailures: Bool {
        state.withLock { state in
            load(&state)?.reports.contains { $0.eventKind == .e2eeDecryptFailed } ?? false
        }
    }

    var isEmpty: Bool { count == 0 }

    var count: Int {
        state.withLock { state in load(&state)?.reports.count ?? 0 }
    }

    private func load(_ snapshot: inout DeliveryReportSnapshot?) -> DeliveryReportSnapshot? {
        if snapshot == nil { snapshot = store.loadSnapshot() }
        return snapshot
    }

    private func save(_ next: DeliveryReportSnapshot, to snapshot: inout DeliveryReportSnapshot?) -> Bool {
        guard store.saveSnapshot(next) else { return false }
        snapshot = next
        return true
    }
}
