import Foundation

/// Where the blocking `GetSealedMessage` calls run (CONTRACT B1). A fetch of up to 20 s must never run on the relay's
/// `Scheduler`, whose one queue runs polling, reconnects and the DELIVERED flush for every message.
protocol E2eeFetchExecuting: Sendable {
    func submit(_ work: @escaping @Sendable () -> Void)
}

/// The live executor: its own serial queue, never the scheduler's.
final class E2eeFetchExecutor: E2eeFetchExecuting {
    private let queue = DispatchQueue(label: "com.sinch.push.e2ee.fetch", qos: .utility)

    func submit(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }
}
