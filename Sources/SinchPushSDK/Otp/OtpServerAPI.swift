import Foundation
import SwiftProtobuf

/// What the server said about an answer (`RespondOtpResponse.Outcome`).
enum OtpServerOutcome: Sendable, Equatable {
    case accepted, alreadyAnswered, expired, unspecified
}

/// The two pull-model calls on `SdkService`. A protocol so the coordinator's tests can use a fake.
/// Errors are thrown as they come (`GrpcWebError` with its status): the caller classifies them.
protocol OtpServerAPI: Sendable {
    /// The user's pending, unexpired requests, oldest first. `messageId` asks for that one request only. `owner` is
    /// the owner key the call is for: a session of another owner fails with `OtpIdentityMismatch`. `isCurrent` is
    /// checked right before each send: when it returns false nothing is sent (`OtpEpochChanged`).
    func listPending(messageId: String?, owner: String, isCurrent: @escaping @Sendable () async -> Bool) async throws -> [OtpRequest]
    /// Sends the user's answer. Repeating the same answer is idempotent on the server. Fails with
    /// `OtpIdentityMismatch` for another owner and `OtpExpiredBeforeSent` when `expiresAt` has passed at send time.
    func respond(messageId: String, result: String, owner: String, expiresAt: Date,
                 isCurrent: @escaping @Sendable () async -> Bool) async throws -> OtpServerOutcome
}

/// The session's token belongs to another user than the call's epoch (or to none): nothing was sent. Not transient.
struct OtpIdentityMismatch: Error {}

/// The caller's identity epoch changed before a send (checked right before each send): nothing was sent. Not transient.
struct OtpEpochChanged: Error {}

/// The request expired before the answer could be sent (checked right before each send). Not transient.
struct OtpExpiredBeforeSent: Error {}

/// `ListPendingOtpRequests` and `RespondOtp` over the push gRPC client, with the same endpoint, Chat JWT and
/// refresh-on-`unauthenticated` handling as `GetOtpTemplate`. Neither the code nor the result is ever logged.
final class GrpcOtpServerAPI: OtpServerAPI {
    /// The gRPC deadline of one call.
    static let callTimeout: Duration = .seconds(10)

    private let session: OtpPushSession
    private let callTimeout: Duration?
    private let now: @Sendable () -> Date

    init(session: OtpPushSession, callTimeout: Duration? = GrpcOtpServerAPI.callTimeout,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.session = session
        self.callTimeout = callTimeout
        self.now = now
    }

    func listPending(messageId: String?, owner: String,
                     isCurrent: @escaping @Sendable () async -> Bool) async throws -> [OtpRequest] {
        let response: Sinch_Push_Sdk_V1beta1_ListPendingOtpRequestsResponse = try await perform(
            path: "ListPendingOtpRequests", request: Self.listRequest(messageId: messageId),
            owner: owner, isCurrent: isCurrent)
        return Self.map(response).filter { messageId == nil || $0.messageId == messageId }
    }

    func respond(messageId: String, result: String, owner: String, expiresAt: Date,
                 isCurrent: @escaping @Sendable () async -> Bool) async throws -> OtpServerOutcome {
        let response: Sinch_Push_Sdk_V1beta1_RespondOtpResponse = try await perform(
            path: "RespondOtp", request: Self.respondRequest(messageId: messageId, result: result),
            owner: owner, expiresAt: expiresAt, isCurrent: isCurrent)
        return Self.outcome(response.outcome)
    }

    /// Check the captured session and JWT owner before each send, including after refreshing an expired token.
    func perform<Req: SwiftProtobuf.Message, Res: SwiftProtobuf.Message>(
        path: String, request: Req, owner: String, expiresAt: Date? = nil,
        isCurrent: @escaping @Sendable () async -> Bool = { true }
    ) async throws -> Res {
        func send(_ model: AuthModel?) async throws -> Res {
            guard let model, model.otpOwnerKey == owner else { throw OtpIdentityMismatch() }
            guard await isCurrent(), session.isCurrent(), !Task.isCancelled else { throw OtpEpochChanged() }
            var timeout = callTimeout
            if let expiresAt {
                let left = expiresAt.timeIntervalSince(now())
                guard left > 0 else { throw OtpExpiredBeforeSent() }
                let remaining = Duration.seconds(left)
                timeout = timeout.map { min($0, remaining) } ?? remaining
            }
            let call = try await session.client.call(
                path: "sinch.push.sdk.v1beta1.SdkService/\(path)", request: request,
                metadata: session.metadata.headers(token: model.accessToken), timeout: timeout)
            guard await isCurrent(), session.isCurrent(), !Task.isCancelled else { throw OtpEpochChanged() }
            // OTP RPCs all require exactly one protobuf message even when it is empty.
            guard call.messages.count == 1, let payload = call.firstMessage else {
                throw GrpcWebError.malformedFrame(reason: "expected one OTP response message")
            }
            return try Res(serializedBytes: payload)
        }

        do {
            return try await send(session.authDataSource.currentAuthorization)
        } catch let error as GrpcWebError where error.grpcStatusCode == GrpcWebStatus.unauthenticated {
            guard await isCurrent(), session.isCurrent(), !Task.isCancelled else { throw OtpEpochChanged() }
            let refreshed = try await session.authDataSource.refreshToken()
            return try await send(refreshed)
        }
    }

    // MARK: - Requests and mapping

    /// An absent id stays absent on the wire (`optional message_id`): every pending request.
    static func listRequest(messageId: String?) -> Sinch_Push_Sdk_V1beta1_ListPendingOtpRequestsRequest {
        Sinch_Push_Sdk_V1beta1_ListPendingOtpRequestsRequest.with {
            if let messageId, !messageId.isEmpty { $0.messageID = messageId }
        }
    }

    static func respondRequest(messageId: String, result: String) -> Sinch_Push_Sdk_V1beta1_RespondOtpRequest {
        Sinch_Push_Sdk_V1beta1_RespondOtpRequest.with {
            $0.messageID = messageId
            $0.result = result
        }
    }

    /// The rows that make a valid request, in the server's order. A row that does not (unknown mode, a code row
    /// without a 4-10 digit code) is skipped with one warning that carries no code.
    static func map(_ response: Sinch_Push_Sdk_V1beta1_ListPendingOtpRequestsResponse) -> [OtpRequest] {
        response.requests.compactMap { row in
            guard let request = map(row) else {
                Logger.warning("OTP list: skipped an invalid request row, mode=\(row.mode.rawValue)")
                return nil
            }
            return request
        }
    }

    static func map(_ row: Sinch_Push_Sdk_V1beta1_OtpRequest) -> OtpRequest? {
        guard !row.messageID.isEmpty else { return nil }
        let mode: OtpMode
        var code: String?
        switch row.mode {
        case .code:
            guard row.hasCode, isValidCode(row.code) else { return nil }
            mode = .code
            code = row.code
        case .approve:
            mode = .approve
        default:
            return nil
        }
        let hint = row.templateHash.isEmpty ? nil : row.templateHash
        let legacyVersion = row.templateVersion == 0 ? nil : row.templateVersion
        return OtpRequest(
            messageId: row.messageID, mode: mode, code: code,
            templateId: legacyVersion == nil ? nil : hint,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(row.expiresAtUnixSeconds)),
            templateVersion: legacyVersion,
            templateHash: legacyVersion == nil ? hint : nil)
    }

    static func outcome(_ value: Sinch_Push_Sdk_V1beta1_RespondOtpResponse.Outcome) -> OtpServerOutcome {
        switch value {
        case .accepted: .accepted
        case .alreadyAnswered: .alreadyAnswered
        case .expired: .expired
        default: .unspecified
        }
    }

    /// 4-10 ASCII digits.
    private static func isValidCode(_ code: String) -> Bool {
        (4...10).contains(code.utf8.count) && code.utf8.allSatisfy { (0x30...0x39).contains($0) }
    }

    /// Retry transient status and transport failures. Ambiguous results never qualify as UNIMPLEMENTED.
    static func isTransient(_ error: Error) -> Bool {
        if error is OtpIdentityMismatch || error is OtpExpiredBeforeSent || error is OtpEpochChanged { return false }
        guard let code = (error as? GrpcWebError)?.grpcStatusCode else { return true }
        switch code {
        case GrpcWebStatus.unavailable, GrpcWebStatus.deadlineExceeded, GrpcWebStatus.unknown,
             GrpcWebStatus.internalError, GrpcWebStatus.resourceExhausted, GrpcWebStatus.aborted,
             GrpcWebStatus.unauthenticated:
            return true
        default:
            return false
        }
    }

    static func statusReason(_ code: Int) -> String {
        code == GrpcWebStatus.internalError ? "internal_error" : GrpcWebStatus.name(code).lowercased()
    }
}
