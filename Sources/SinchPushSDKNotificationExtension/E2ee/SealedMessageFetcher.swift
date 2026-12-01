import Foundation

/// `sinch.push.sdk.v1beta1.SdkService/GetSealedMessage` over gRPC-web, as a plain HTTPS POST (CONTRACT E13).
///
/// The one `SdkService` call that carries no Chat JWT: the fetch token of the hint is the credential, so the request has
/// no `Authorization` header. Encoded and decoded by hand, as `GRPCWebReportEvents` is: `GetSealedMessageRequest.fetch_token = 1`
/// and `GetSealedMessageResponse { bytes envelope = 1; int64 expires_at_unix_seconds = 2 }`.
package enum GRPCWebGetSealedMessage {
    package static let path = "sinch.push.sdk.v1beta1.SdkService/GetSealedMessage"

    /// Builds the bearer POST only for HTTPS endpoints. The fetch token is the only credential.
    package static func request(baseURL: URL, timeout: TimeInterval, token: String) -> URLRequest? {
        guard baseURL.scheme?.lowercased() == "https", let host = baseURL.host, !host.isEmpty else { return nil }
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue(GRPCWebReportEvents.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(GRPCWebReportEvents.contentType, forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "X-Grpc-Web")
        request.httpShouldHandleCookies = false
        request.httpBody = body(token: token)
        return request
    }

    /// The gRPC-web body: one uncompressed message frame (`0x00`, big-endian length, protobuf).
    package static func body(token: String) -> Data {
        var message = Data()
        let bytes = Data(token.utf8)
        if !bytes.isEmpty {
            message.append(0x0A) // field 1, length-delimited
            appendVarint(UInt64(bytes.count), to: &message)
            message.append(bytes)
        }
        var framed = Data([0x00])
        withUnsafeBytes(of: UInt32(message.count).bigEndian) { framed.append(contentsOf: $0) }
        framed.append(message)
        return framed
    }

    /// What one attempt came to (see ``SealedFetchOutcome``).
    package typealias Attempt = SealedFetchOutcome

    /// The largest response the extension reads: a 32 891 byte envelope plus framing. A larger body is refused.
    package static let maxResponseBytes = 40_000

    package static func classify(httpStatus: Int, headerGrpcStatus: String?, body: Data) -> Attempt {
        guard body.count <= maxResponseBytes else { return .terminal }
        switch GRPCWebReportEvents.outcome(httpStatus: httpStatus, headerGrpcStatus: headerGrpcStatus, body: body) {
        case .success:
            if let envelope = envelope(in: body), !envelope.isEmpty { return .envelope(envelope) }
            return .terminal
        case .httpFailure(let status):
            return (500..<600).contains(status) || status == 429 ? .retryable : .terminal
        case .grpcFailure(let status, _):
            // H15, the same on every platform: 4 DEADLINE_EXCEEDED, 8 RESOURCE_EXHAUSTED (a rate limit: later works)
            // and 14 UNAVAILABLE are retryable; NOT_FOUND and every other code are final.
            return [4, 8, 14].contains(status) ? .retryable : .terminal
        case .malformed:
            return .retryable
        }
    }

    /// The `envelope` bytes of the first message frame.
    package static func envelope(in body: Data) -> Data? {
        let bytes = [UInt8](body)
        var offset = 0
        while bytes.count - offset >= 5 {
            let flag = bytes[offset]
            let length = bytes[(offset + 1)...(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            offset += 5
            guard length >= 0, offset + length <= bytes.count else { return nil }
            if flag & 0x80 == 0 { return envelopeField(in: Array(bytes[offset..<(offset + length)])) }
            offset += length
        }
        return nil
    }

    private static func envelopeField(in message: [UInt8]) -> Data? {
        var offset = 0
        var envelope: Data?
        while offset < message.count {
            guard let tag = readVarint(message, &offset) else { return nil }
            switch tag & 7 {
            case 0:
                guard readVarint(message, &offset) != nil else { return nil }
            case 1:
                offset += 8
            case 5:
                offset += 4
            case 2:
                guard let length = readVarint(message, &offset), length <= UInt64(message.count - offset) else { return nil }
                let end = offset + Int(length)
                if tag >> 3 == 1 { envelope = Data(message[offset..<end]) }
                offset = end
            default:
                return nil
            }
            guard offset <= message.count else { return nil }
        }
        return envelope
    }

    private static func readVarint(_ bytes: [UInt8], _ offset: inout Int) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while offset < bytes.count, shift < 64 {
            let byte = bytes[offset]
            offset += 1
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        return nil
    }

    private static func appendVarint(_ value: UInt64, to data: inout Data) {
        var rest = value
        while rest >= 0x80 {
            data.append(UInt8(rest & 0x7F) | 0x80)
            rest >>= 7
        }
        data.append(UInt8(rest))
    }
}

/// The fetch adapter: `GetSealedMessage` over gRPC-web with an ephemeral `URLSession`, no `Authorization` header, 10 s per
/// attempt, up to 3 attempts, 20 s in all (CONTRACT E13). Used by the notification service extension and, with a base URL
/// of its own, by the app. Blocking: callers run it off the relay's scheduler (B1) and off the main thread.
///
/// One ephemeral session serves all attempts of one fetch and is invalidated when the fetch ends (R5); a cancel only
/// cancels the running task and stops later attempts. The
/// body is streamed: a response that announces more than ``GRPCWebGetSealedMessage/maxResponseBytes``, or that grows past
/// it, is cancelled at once and never buffered whole (R6).
///
/// `NOT_FOUND` is final. `cancel()` ends the fetch in flight and every later attempt (the
/// extension's `timeWillExpire`, a hard stop).
package final class GRPCWebSealedMessageFetcher: SealedMessageFetcher, @unchecked Sendable {
    package static let attemptTimeout: TimeInterval = 10
    package static let maxAttempts = 3
    package static let totalBudget: TimeInterval = 20

    private let baseURL: URL
    private let configuration: URLSessionConfiguration
    private let attemptTimeout: TimeInterval
    private let maxAttempts: Int
    private let totalBudget: TimeInterval
    private let lock = NSLock()
    private var cancelled = false
    private var task: URLSessionDataTask?

    /// - Parameters:
    ///   - configuration: Tests pass one with a `URLProtocol`. The default is ephemeral: no cache, no cookies, no credentials.
    package init(baseURL: URL, configuration: URLSessionConfiguration = .ephemeral,
                 attemptTimeout: TimeInterval = GRPCWebSealedMessageFetcher.attemptTimeout,
                 maxAttempts: Int = GRPCWebSealedMessageFetcher.maxAttempts,
                 totalBudget: TimeInterval = GRPCWebSealedMessageFetcher.totalBudget) {
        self.baseURL = baseURL
        self.configuration = configuration
        self.attemptTimeout = attemptTimeout
        self.maxAttempts = max(1, maxAttempts)
        self.totalBudget = totalBudget
    }

    package func fetchEnvelope(token: String) -> Data? {
        if case .envelope(let envelope) = fetchOutcome(token: token) { return envelope }
        return nil
    }

    /// The fetch with its end told apart: an envelope, a terminal answer (`NOT_FOUND`, over the size cap, ...: do not
    /// try again later) or a retryable one (transport, 5xx, the budget, a cancel).
    package func fetchOutcome(token: String) -> SealedFetchOutcome {
        let collector = StreamCollector(cap: GRPCWebGetSealedMessage.maxResponseBytes)
        let made = URLSession(configuration: configuration, delegate: collector, delegateQueue: nil)
        defer { made.finishTasksAndInvalidate() }
        if isCancelled { return .retryable }
        let deadline = ProcessInfo.processInfo.systemUptime + totalBudget
        for _ in 0..<maxAttempts {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0, !isCancelled else { return .retryable }
            switch attempt(token: token, timeout: min(attemptTimeout, remaining), session: made, collector: collector) {
            case .envelope(let envelope): return .envelope(envelope)
            case .terminal: return isCancelled ? .retryable : .terminal
            case .retryable: continue
            }
        }
        return .retryable
    }

    /// Ends the fetch in flight; this fetcher then answers `nil` at once. Only the running task is cancelled: the session
    /// is closed by the fetch's own `defer`, so a task is never created on an invalidated session (that raises an
    /// `NSGenericException`, which would crash the extension, R5).
    package func cancel() {
        let running = lock.withLock { () -> URLSessionDataTask? in
            cancelled = true
            return task
        }
        running?.cancel()
    }

    private var isCancelled: Bool { lock.withLock { cancelled } }

    private func attempt(token: String, timeout: TimeInterval, session: URLSession,
                         collector: StreamCollector) -> SealedFetchOutcome {
        guard let request = GRPCWebGetSealedMessage.request(baseURL: baseURL, timeout: timeout, token: token) else {
            return .terminal
        }
        // Checked and registered under the lock: a `cancel()` either lands before (no task is made) or sees the task and
        // cancels it. The session is still open here, as only the fetch's `defer` invalidates it.
        let created: URLSessionDataTask? = lock.withLock {
            guard !cancelled else { return nil }
            let made = session.dataTask(with: request)
            collector.begin(task: made)
            task = made
            return made
        }
        guard let created else { return .terminal }
        let deadline = DispatchTime.now() + timeout
        created.resume()
        let finished = collector.wait(until: deadline)
        lock.withLock { task = nil }
        if !finished {
            // R13: the wait timed out; do not leave the request running.
            created.cancel()
            return .retryable
        }
        let result = collector.result()
        if result.overCap { return .terminal }
        if result.failed || result.body == nil { return isCancelled ? .terminal : .retryable }
        guard let http = result.response, let body = result.body else { return .retryable }
        return GRPCWebGetSealedMessage.classify(
            httpStatus: http.statusCode, headerGrpcStatus: http.value(forHTTPHeaderField: "grpc-status"), body: body)
    }

    /// The streamed answer of one attempt: collects the body up to `cap` and cancels past it.
    private final class StreamCollector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        struct Result {
            var response: HTTPURLResponse?
            var body: Data?
            var failed: Bool
            var overCap: Bool
        }

        private let cap: Int
        private let lock = NSLock()
        private var semaphore = DispatchSemaphore(value: 0)
        private var current: URLSessionTask?
        private var response: HTTPURLResponse?
        private var body = Data()
        private var failed = false
        private var overCap = false
        private var completed = false

        init(cap: Int) { self.cap = cap }

        func begin(task: URLSessionTask) {
            lock.withLock {
                current = task
                response = nil
                body = Data()
                failed = false
                overCap = false
                completed = false
                semaphore = DispatchSemaphore(value: 0)
            }
        }

        func wait(until deadline: DispatchTime) -> Bool {
            let waiting = lock.withLock { semaphore }
            return waiting.wait(timeout: deadline) == .success
        }

        func result() -> Result {
            lock.withLock { Result(response: response, body: completed && !failed ? body : nil, failed: failed, overCap: overCap) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            // The request body contains a fetch token scoped to the configured endpoint. Finish on the redirect status
            // without waiting for its body.
            let signal = lock.withLock { () -> DispatchSemaphore? in
                guard task === current, !completed else { return nil }
                self.response = response
                completed = true
                return semaphore
            }
            completionHandler(nil)
            task.cancel()
            signal?.signal()
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let tooBig = lock.withLock { () -> Bool in
                guard dataTask === current, !completed else { return false }
                self.response = response as? HTTPURLResponse
                // `expectedContentLength` is -1 when the length is unknown: the running count below guards that case.
                if response.expectedContentLength > Int64(cap) { overCap = true }
                return overCap
            }
            completionHandler(tooBig ? .cancel : .allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let tooBig = lock.withLock { () -> Bool in
                guard dataTask === current, !completed, !overCap else { return false }
                guard data.count <= cap - body.count else {
                    overCap = true
                    body = Data()
                    return true
                }
                body.append(data)
                return false
            }
            if tooBig { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let signal = lock.withLock { () -> DispatchSemaphore? in
                guard task === current, !completed else { return nil }
                completed = true
                if error != nil { failed = true }
                return semaphore
            }
            signal?.signal()
        }
    }
}
