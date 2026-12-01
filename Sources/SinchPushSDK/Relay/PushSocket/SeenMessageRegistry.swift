import Foundation
import SinchPushSDKNotificationExtension
import os

/// The dedupe set shared by the socket and the APNs paths. One instance per process,
/// owned by the SDK, so a message arriving over both channels is shown once.
///
/// Thread-safe: the socket runs on its scheduler, and the APNs callbacks run on
/// whatever queue UIKit picks. Persists under `seenMessageIds` through ``SocketStateStore``.
///
/// With a ``SharedSeenStore`` whose App Group is set (`initialize` with `appGroup`), the set lives in that one file
/// instead, which the notification service extension marks too (CONTRACT F8, F21). The `UserDefaults` ids are copied
/// into the file once, even when the extension created it first.
final class SeenMessageRegistry: Sendable {
    private struct State {
        var seen = SeenSet()
        /// Loaded on first use, so ids persisted before construction are seen.
        var didLoad = false
        var migratedAppGroup: String?
    }

    private let store: SocketStateStore
    private let shared: SharedSeenStore?
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(store: SocketStateStore, shared: SharedSeenStore? = nil) {
        self.store = store
        self.shared = shared
    }

    /// The shared file, when the App Group is set.
    private var sharedFile: SharedSeenStore? {
        guard let file = shared?.frozen(), file.isAvailable else { return nil }
        return file
    }

    /// Records `id`. Returns `true` when new, and `false` on a hit, when the caller
    /// presents nothing again. The set is persisted under the lock before returning,
    /// so the id is durable before DELIVERED is sent.
    @discardableResult
    func markSeen(_ id: String) -> Bool {
        state.withLock { state in
            let file = sharedFile
            loadIfNeeded(&state, file: file)
            if let file {
                // The file decides: the extension may have marked the id since this process last looked.
                let isNew = file.markSeen(id)
                _ = state.seen.insert(id)
                return isNew
            }
            guard state.seen.insert(id) else { return false }
            store.saveSeenMessageIDs(state.seen.persisted)
            return true
        }
    }

    /// Whether `id` has been marked, without marking it.
    func contains(_ id: String) -> Bool {
        state.withLock { state in
            let file = sharedFile
            loadIfNeeded(&state, file: file)
            if let file { return file.contains(id) }
            return state.seen.contains(id)
        }
    }

    /// The channel that marked `id`: `.apns` for an id the extension marked after opening the push (F21). `nil` for an
    /// id this process marked, and without a shared file.
    func channel(of id: String) -> SeenChannel? {
        state.withLock { state in
            let file = sharedFile
            loadIfNeeded(&state, file: file)
            return file?.channel(of: id)
        }
    }

    /// Oldest first.
    var snapshot: [String] {
        state.withLock { state in
            let file = sharedFile
            loadIfNeeded(&state, file: file)
            if let file { return file.ids }
            return state.seen.persisted
        }
    }

    private func loadIfNeeded(_ state: inout State, file: SharedSeenStore?) {
        if let file, let group = file.appGroup {
            if state.migratedAppGroup != group, file.migrateLegacy(store.loadSeenMessageIDs()) {
                state.migratedAppGroup = group
            }
            return
        }
        guard !state.didLoad else { return }
        state.didLoad = true
        state.seen = SeenSet(persisted: store.loadSeenMessageIDs())
    }
}
