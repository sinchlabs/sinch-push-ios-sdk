import Foundation
import SinchPushSDKNotificationExtension
import SwiftProtobuf
import os

/// Fetches a sealed message using its push token as the only credential.
struct PushAPISealedMessageFetcher: SealedMessageFetcher {
    private static let maximumResponseBytes = 40_000

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    private let baseURL: URL

    init(baseURL: URL) {
        self.baseURL = baseURL
    }

    func fetchEnvelope(token: String) -> Data? {
        guard case .envelope(let envelope) = fetchOutcome(token: token) else { return nil }
        return envelope
    }

    func fetchOutcome(token: String) -> SealedFetchOutcome {
        // The shared decryptor uses a synchronous interface. The app always calls it on its fetch executor.
        let result = OSAllocatedUnfairLock(initialState: SealedFetchOutcome.retryable)
        let finished = DispatchSemaphore(value: 0)
        let worker = Task {
            let outcome = await fetch(token: token)
            result.withLock { $0 = outcome }
            finished.signal()
        }
        guard finished.wait(timeout: .now() + 20) == .success else {
            worker.cancel()
            return .retryable
        }
        return result.withLock { $0 }
    }

    private func fetch(token: String) async -> SealedFetchOutcome {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let deadline = ContinuousClock.now + .seconds(20)
        for _ in 0..<3 {
            let remaining = (deadline - ContinuousClock.now).seconds
            guard remaining > 0, !Task.isCancelled else { break }
            guard let request = GRPCWebGetSealedMessage.request(baseURL: baseURL, timeout: min(10, remaining),
                                                               token: token) else { return .terminal }
            let outcome = await fetch(request, session: session)
            if outcome != .retryable { return outcome }
        }
        return .retryable
    }

    private func fetch(_ request: URLRequest, session: URLSession) async -> SealedFetchOutcome {
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { return .retryable }
            guard (200..<300).contains(http.statusCode) else {
                bytes.task.cancel()
                return (500..<600).contains(http.statusCode) || http.statusCode == 429 ? .retryable : .terminal
            }

            var data = Data()
            if response.expectedContentLength > Self.maximumResponseBytes {
                bytes.task.cancel()
                return .terminal
            }
            for try await byte in bytes {
                guard data.count < Self.maximumResponseBytes else {
                    bytes.task.cancel()
                    return .terminal
                }
                data.append(byte)
            }
            let body = try GrpcWebFraming.parse(data)
            let headerStatus = http.value(forHTTPHeaderField: "grpc-status").flatMap(Int.init)
            if let status = body.trailerStatus ?? headerStatus, status != GrpcWebStatus.ok {
                return [GrpcWebStatus.deadlineExceeded, GrpcWebStatus.resourceExhausted, GrpcWebStatus.unavailable]
                    .contains(status) ? .retryable : .terminal
            }
            guard let first = body.messages.first,
                  let sealed = try? Sinch_Push_Sdk_V1beta1_GetSealedMessageResponse(serializedBytes: first),
                  !sealed.envelope.isEmpty, sealed.envelope.count <= E2eeEnvelope.maxBinaryEnvelopeBytes else {
                return .terminal
            }
            return .envelope(sealed.envelope)
        } catch {
            return .retryable
        }
    }
}
