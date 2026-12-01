import Foundation
import SinchPushSDKNotificationExtension
import XCTest

/// A `URLProtocol` that answers every request with what the test sets.
private final class StubSealedMessageProtocol: URLProtocol {
    struct Answer {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        /// Sent as separate chunks after `body`: a body that grows while it streams.
        var chunks: [Data] = []
        var redirect: URL?
        /// Never answers: the request stays open until it is cancelled.
        var hangs = false
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var answers: [Answer] = []
    nonisolated(unsafe) private static var _requests: [URLRequest] = []
    nonisolated(unsafe) private static var _bodies: [Data] = []

    static func reset(_ answers: [Answer]) {
        lock.withLock {
            self.answers = answers
            _requests = []
            _bodies = []
        }
    }

    static var requests: [URLRequest] { lock.withLock { _requests } }
    static var bodies: [Data] { lock.withLock { _bodies } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = Self.readBody(request)
        let answer = Self.lock.withLock { () -> Answer in
            Self._requests.append(request)
            Self._bodies.append(body)
            return Self.answers.isEmpty ? Answer(status: 500) : Self.answers.removeFirst()
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/2",
                                       headerFields: answer.headers)!
        if let redirect = answer.redirect {
            var follow = request
            follow.url = redirect
            client?.urlProtocol(self, wasRedirectedTo: follow, redirectResponse: response)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if answer.hangs { return }
        client?.urlProtocol(self, didLoad: answer.body)
        for chunk in answer.chunks { client?.urlProtocol(self, didLoad: chunk) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

final class SealedMessageFetcherTests: XCTestCase {
    private let baseURL = URL(string: "https://push.test")!

    func testFetchUsesTheVectorTokenAndNoAuthorizationHeader() throws {
        let vector = try NotificationE2eeVectors.load().rpcExamples.getSealedMessage
        let envelope = try XCTUnwrap(Data(base64Encoded: vector.response.envelope))
        StubSealedMessageProtocol.reset([.init(body: responseFrame(envelope: envelope))])

        XCTAssertEqual(fetcher().fetchOutcome(token: vector.request.fetchToken), .envelope(envelope))
        let request = try XCTUnwrap(StubSealedMessageProtocol.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/sinch.push.sdk.v1beta1.SdkService/GetSealedMessage")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(StubSealedMessageProtocol.bodies.first, GRPCWebGetSealedMessage.body(token: vector.request.fetchToken))
    }

    func testInsecureEndpointsCannotMakeRequests() {
        StubSealedMessageProtocol.reset([])
        for url in ["http://push.test", "http://localhost:9000", "file:///tmp/push", "https:///push"] {
            let baseURL = URL(string: url)!
            XCTAssertNil(GRPCWebGetSealedMessage.request(baseURL: baseURL, timeout: 1, token: "secret"))
            XCTAssertEqual(fetcher(baseURL: baseURL).fetchOutcome(token: "secret"), .terminal)
        }
        XCTAssertTrue(StubSealedMessageProtocol.requests.isEmpty)
    }

    func testRedirectResponseIsTerminal() {
        for target in ["https://redirect.test/push", "http://push.test/push"] {
            StubSealedMessageProtocol.reset([.init(status: 307, headers: ["Location": target], redirect: URL(string: target))])
            XCTAssertEqual(fetcher().fetchOutcome(token: "secret"), .terminal)
            XCTAssertEqual(StubSealedMessageProtocol.requests.map { $0.url?.absoluteString },
                           ["https://push.test/\(GRPCWebGetSealedMessage.path)"])
        }
    }

    func testUnavailableIsRetriedButNotFoundIsTerminal() {
        StubSealedMessageProtocol.reset([.init(headers: ["grpc-status": "14"]), .init(headers: ["grpc-status": "5"])])
        XCTAssertEqual(fetcher().fetchOutcome(token: "token"), .terminal)
        XCTAssertEqual(StubSealedMessageProtocol.requests.count, 2)
    }

    func testOversizedResponseIsTerminalWhetherAnnouncedOrStreamed() {
        let cap = GRPCWebGetSealedMessage.maxResponseBytes
        let answers: [StubSealedMessageProtocol.Answer] = [
            .init(headers: ["Content-Length": String(cap + 1)]),
            .init(body: Data(count: cap), chunks: [Data([1])])
        ]
        for answer in answers {
            StubSealedMessageProtocol.reset([answer])
            XCTAssertEqual(fetcher().fetchOutcome(token: "token"), .terminal)
            XCTAssertEqual(StubSealedMessageProtocol.requests.count, 1)
        }
    }

    func testTotalBudgetBoundsAnAttemptThatNeverAnswers() {
        StubSealedMessageProtocol.reset([.init(hangs: true)])
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertEqual(fetcher(totalBudget: 0.3).fetchOutcome(token: "token"), .retryable)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1.5)
        XCTAssertEqual(StubSealedMessageProtocol.requests.count, 1)
    }

    private func fetcher(baseURL: URL? = nil, totalBudget: TimeInterval = 10) -> GRPCWebSealedMessageFetcher {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubSealedMessageProtocol.self]
        return GRPCWebSealedMessageFetcher(baseURL: baseURL ?? self.baseURL, configuration: configuration,
                                           attemptTimeout: 2, totalBudget: totalBudget)
    }

    private func responseFrame(envelope: Data) -> Data {
        var message = Data([0x0A])
        var count = envelope.count
        while count >= 0x80 {
            message.append(UInt8(count & 0x7F) | 0x80)
            count >>= 7
        }
        message.append(UInt8(count))
        message.append(envelope)
        message.append(contentsOf: [0x10, 0x05]) // expires_at_unix_seconds = 5
        return frame(message, flag: 0x00) + frame(Data("grpc-status: 0\r\n".utf8), flag: 0x80)
    }

    private func frame(_ bytes: Data, flag: UInt8) -> Data {
        var data = Data([flag])
        withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { data.append(contentsOf: $0) }
        data.append(bytes)
        return data
    }
}
