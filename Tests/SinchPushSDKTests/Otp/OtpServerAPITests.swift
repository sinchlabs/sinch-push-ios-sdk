import Foundation
import SwiftProtobuf
import XCTest
@testable import SinchPushSDK

@MainActor
final class OtpServerAPITests: XCTestCase {
    private let auth = FakeAuthDataSource()

    private func makeSession(_ initial: AuthModel, refresh: AuthModel? = nil) -> OtpPushSession {
        auth.currentAuthorization = initial
        auth.refreshResults = refresh.map { [.success($0)] } ?? []
        OtpURLProtocol.state.value = .init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OtpURLProtocol.self]
        return OtpPushSession(
            authDataSource: auth,
            client: GrpcWebClient(baseURL: URL(string: "https://otp.example.test")!,
                                  session: URLSession(configuration: configuration)),
            projectId: initial.projectID, ownerKey: initial.otpOwnerKey)
    }

    func testExpiredJWTRefreshesOnceAndOnlyRetriesForSameOwner() async throws {
        let expired = makeAuthModel(claims: ["uuid": "u", "appId": "a", "exp": 1])
        let renewed = makeAuthModel(claims: ["uuid": "u", "appId": "a", "exp": 4_000_000_000])
        let session = makeSession(expired, refresh: renewed)
        let owner = try XCTUnwrap(session.ownerKey)
        let list = Sinch_Push_Sdk_V1beta1_ListPendingOtpRequestsResponse.with {
            $0.requests = [
                .with {
                    $0.messageID = "m-1"
                    $0.mode = .approve
                    $0.expiresAtUnixSeconds = 4_000_000_000
                    $0.templateHash = "latest-fingerprint"
                },
                .with {
                    $0.messageID = "m-2"
                    $0.mode = .approve
                    $0.expiresAtUnixSeconds = 4_000_000_000
                }
            ]
        }
        OtpURLProtocol.state.value.replies = [
            ([:], GrpcWebFraming.trailerFrame(["grpc-status": "16"])),
            ([:], try success(list))
        ]

        let requests = try await GrpcOtpServerAPI(session: session).listPending(messageId: "m-1", owner: owner) { true }
        XCTAssertEqual(auth.refreshCount, 1)
        XCTAssertEqual(OtpURLProtocol.state.value.tokens, [expired.accessToken, renewed.accessToken])
        XCTAssertEqual(requests.map(\.requestId), ["m-1"])
        XCTAssertEqual(requests.first?.templateHash, "latest-fingerprint")
        XCTAssertNil(requests.first?.templateId)
        XCTAssertNil(requests.first?.templateVersion)
    }

    func testStrictStatusOnListRespondAndExplicitFetch() async throws {
        let session = makeSession(makeAuthModel())
        let owner = try XCTUnwrap(session.ownerKey)
        let api = GrpcOtpServerAPI(session: session)
        let expiry = Date().addingTimeInterval(30)
        let accepted = Sinch_Push_Sdk_V1beta1_RespondOtpResponse.with { $0.outcome = .accepted }
        let template = Sinch_Push_Sdk_V1beta1_GetOtpTemplateResponse.with { $0.title = "Lab only" }
        OtpURLProtocol.state.value.replies = [
            (["grpc-status": "12"], Data()),
            ([:], GrpcWebFraming.frame(try accepted.serializedData())),
            ([:], try success(accepted)),
            (["grpc-status": "0"], GrpcWebFraming.frame(try template.serializedData()))
        ]

        do {
            _ = try await api.listPending(messageId: nil, owner: owner) { true }
            XCTFail("Expected UNIMPLEMENTED")
        } catch let error as GrpcWebError {
            XCTAssertEqual(error.grpcStatusCode, GrpcWebStatus.unimplemented)
        }

        do {
            _ = try await api.respond(messageId: "m-1", result: OtpResult.approved, owner: owner, expiresAt: expiry) { true }
            XCTFail("Expected a missing-status error")
        } catch let error as GrpcWebError {
            XCTAssertEqual(error, .missingStatus(sawResponseMessage: true))
        }

        let outcome = try await api.respond(
            messageId: "m-1", result: OtpResult.approved, owner: owner, expiresAt: expiry) { true }
        XCTAssertEqual(outcome, .accepted)
        let fetched = try await GrpcOtpTemplateFetcher(session: session).fetchTemplate(templateId: "legacy")
        XCTAssertEqual(fetched.title, "Lab only")
        XCTAssertEqual(OtpURLProtocol.state.value.methods,
                       ["ListPendingOtpRequests", "RespondOtp", "RespondOtp", "GetOtpTemplate"])
    }

    func testRefreshWithDifferentOwnerDoesNotSendAgain() async throws {
        let session = makeSession(makeAuthModel(), refresh: makeAuthModel(claims: ["uuid": "other", "appId": "app"]))
        let owner = try XCTUnwrap(session.ownerKey)
        OtpURLProtocol.state.value.replies = [(["grpc-status": "16"], Data())]
        do {
            _ = try await GrpcOtpServerAPI(session: session).listPending(messageId: nil, owner: owner) { true }
            XCTFail("The replacement identity must not send")
        } catch is OtpIdentityMismatch {
            XCTAssertEqual(OtpURLProtocol.state.value.methods, ["ListPendingOtpRequests"])
        }
    }

    func testSameOwnerRebindKeepsAHeldListResponse() async throws {
        let response = Sinch_Push_Sdk_V1beta1_ListPendingOtpRequestsResponse.with {
            $0.requests = [.with {
                $0.messageID = "m-1"
                $0.mode = .approve
                $0.expiresAtUnixSeconds = 4_000_000_000
            }]
        }
        let rows = try await completeAcrossSameOwnerRebind(response) { api, owner in
            try await api.listPending(messageId: "m-1", owner: owner) { true }
        }
        XCTAssertEqual(rows.map(\.messageId), ["m-1"])
        XCTAssertEqual(OtpURLProtocol.state.value.methods, ["ListPendingOtpRequests"])
    }

    func testSameOwnerRebindKeepsAnAcceptedRespondResult() async throws {
        let response = Sinch_Push_Sdk_V1beta1_RespondOtpResponse.with { $0.outcome = .accepted }
        let result = try await completeAcrossSameOwnerRebind(response) { api, owner in
            try await api.respond(messageId: "m-1", result: OtpResult.approved, owner: owner,
                                  expiresAt: Date().addingTimeInterval(30)) { true }
        }
        XCTAssertEqual(result, .accepted)
        XCTAssertEqual(OtpURLProtocol.state.value.methods, ["RespondOtp"])
    }

    private func completeAcrossSameOwnerRebind<Response: Sendable>(
        _ response: some SwiftProtobuf.Message, operation: @escaping @Sendable (GrpcOtpServerAPI, String) async throws -> Response
    ) async throws -> Response {
        let model = makeAuthModel()
        let transport = makeSession(model)
        let sdk = SinchPushSDK()
        sdk.otpCoordinator.isEnabled = false
        let config = makeAppConfig(region: model.region)
        let counter = sdk.identityChangeCounter
        let original = counter.withLock { $0 }
        sdk.setOtpSession(config: config, auth: auth) { counter.withLock { $0 } == original }
        let binding = try XCTUnwrap(sdk.otpSession)
        let stubbedBinding = OtpPushSession(authDataSource: binding.authDataSource, client: transport.client,
                                           ownerKey: binding.ownerKey, isCurrent: binding.isCurrent)
        let owner = try XCTUnwrap(binding.ownerKey)
        let replacementAuth = FakeAuthDataSource()
        replacementAuth.currentAuthorization = model
        OtpURLProtocol.state.value.replies = [([:], try success(response))]
        OtpURLProtocol.state.value.holdReply = true

        let call = Task { try await operation(GrpcOtpServerAPI(session: stubbedBinding), owner) }
        defer { call.cancel() }
        await waitUntil { OtpURLProtocol.state.value.pendingReply != nil }
        let reply = try XCTUnwrap(OtpURLProtocol.state.value.pendingReply)

        let rebind = counter.withLock { generation in
            generation += 1
            return generation
        }
        sdk.setOtpSession(config: config, auth: replacementAuth) { counter.withLock { $0 } == rebind }
        XCTAssertTrue(sdk.otpSession?.authDataSource === replacementAuth)
        OtpURLProtocol.state.value.pendingReply = nil
        reply()
        return try await call.value
    }

    private func success(_ message: some SwiftProtobuf.Message) throws -> Data {
        GrpcWebFraming.frame(try message.serializedData()) + GrpcWebFraming.trailerFrame(["grpc-status": "0"])
    }
}

private final class OtpURLProtocol: URLProtocol, @unchecked Sendable {
    struct State {
        var replies: [([String: String], Data)] = []
        var tokens: [String] = []
        var methods: [String] = []
        var holdReply = false
        var pendingReply: (@Sendable () -> Void)?
    }
    static let state = SharedBox(State())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var state = Self.state.value
        guard !state.replies.isEmpty, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        state.tokens.append(request.value(forHTTPHeaderField: "authorization") ?? "")
        state.methods.append(url.lastPathComponent)
        let (headers, body) = state.replies.removeFirst()
        let reply: @Sendable () -> Void = { [self] in
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
        if state.holdReply { state.pendingReply = reply }
        Self.state.value = state
        if !state.holdReply { reply() }
    }

    override func stopLoading() {}
}
