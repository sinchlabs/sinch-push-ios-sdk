import Foundation
import SwiftProtobuf

enum PushRepositoryError: Error, Sendable {
    case internalError
}

protocol PushRepository: Sendable {
    /// - Parameter deviceInfo: sent with the token for relay routing. `nil` subscribes without device fields.
    /// - Returns: The subscriber id the server sent with the Subscribe response, when it sent one.
    @discardableResult
    func sendDeviceToken(token: String, deviceInfo: DeviceInfo?) async throws -> String?
    func unsubscribe(_ currentDeviceToken: String) async throws
    func confirmUnsubscribe(_ token: String) async throws

    func sendDeviceToken(token: String,
                         deviceInfo: DeviceInfo?,
                         completion: @escaping @Sendable (Result<Void, Error>) -> Void)
    func unsubscribe(_ currentDeviceToken: String,
                     _ completion: @escaping @Sendable (Result<Void, Error>) -> Void)

    func subscribe(token: String, deviceInfo: DeviceInfo?,
                   completion: @escaping @Sendable (Result<String?, Error>) -> Void)
    func subscribe(token: String, deviceInfo: DeviceInfo?, encryptionKey: E2eeSubscribeKey,
                   completion: @escaping @Sendable (Result<String?, Error>) -> Void)
}

extension PushRepository {
    func confirmUnsubscribe(_ token: String) async throws { try await unsubscribe(token) }

    func subscribe(token: String, deviceInfo: DeviceInfo?,
                   completion: @escaping @Sendable (Result<String?, Error>) -> Void) {
        sendDeviceToken(token: token, deviceInfo: deviceInfo) { completion($0.map { nil }) }
    }
    func subscribe(token: String, deviceInfo: DeviceInfo?, encryptionKey: E2eeSubscribeKey,
                   completion: @escaping @Sendable (Result<String?, Error>) -> Void) {
        guard encryptionKey == .none else {
            completion(.failure(PushRepositoryError.internalError))
            return
        }
        subscribe(token: token, deviceInfo: deviceInfo, completion: completion)
    }

}

final class DefaultPushRepository: PushRepository, @unchecked Sendable {

    /// The push service methods, over the native gRPC host with the gRPC-web framing.
    enum Path {
        static let subscribe = "sinch.push.sdk.v1beta1.SdkService/Subscribe"
        static let unsubscribe = "sinch.push.sdk.v1beta1.SdkService/Unsubscribe"
    }

    /// A subscribe waits at most this long, so a login does not hang on the network.
    static let callTimeout: Duration = .seconds(5)

    private let authDataSource: AuthDataSource
    private let client: PushAPIClient?
    private let metadata: StandardMetadata

    init(region: Region,
         authDataSource: AuthDataSource,
         client: PushAPIClient? = nil,
         metadata: StandardMetadata = .init()) {
        self.authDataSource = authDataSource
        self.client = client ?? DefaultPushAPIClient(region: region)
        self.metadata = metadata
    }

    // MARK: - Async API

    @discardableResult
    func sendDeviceToken(token: String, deviceInfo: DeviceInfo?) async throws -> String? {
        try await subscribe(request: subscription(token: token, deviceInfo: deviceInfo, encryptionKey: .none),
                            headers: metadata.headers(token: try? authDataSource.currentAccessToken()))
    }

    private func subscription(token: String, deviceInfo: DeviceInfo?, encryptionKey: E2eeSubscribeKey)
        -> Sinch_Push_Sdk_V1beta1_SubscribeRequest {
        Self.subscribeRequest(token: token, config: authDataSource.currentConfigID,
                              deviceInfo: deviceInfo, encryptionKey: encryptionKey)
    }

    private func subscribe(request: Sinch_Push_Sdk_V1beta1_SubscribeRequest, headers: [String: String]) async throws -> String? {
        guard let client = self.client?.grpcWebClient else { throw PushRepositoryError.internalError }
        let response: Sinch_Push_Sdk_V1beta1_SubscribeResponse = try await client.unary(
            path: Path.subscribe, request: request, metadata: headers, timeout: Self.callTimeout)
        return response.hasSubscriberID ? response.subscriberID : nil
    }

    /// Omits empty optional fields, and all device fields when the installation id is unavailable.
    static func subscribeRequest(token: String,
                                 config: String,
                                 deviceInfo: DeviceInfo?,
                                 encryptionKey: E2eeSubscribeKey = .none) -> Sinch_Push_Sdk_V1beta1_SubscribeRequest {
        Sinch_Push_Sdk_V1beta1_SubscribeRequest.with {
            if !token.isEmpty {
                $0.token = token
            }
            if !config.isEmpty {
                $0.config = config
            }
            guard let info = deviceInfo?.subscribable else { return }
            switch encryptionKey {
            case .none:
                break
            case .key(let kid, let publicKey, let createdAt):
                $0.encryptionKey = Sinch_Push_Sdk_V1beta1_DeviceEncryptionKey.with {
                    $0.publicKey = publicKey
                    $0.keyID = kid
                    $0.createdAtUnixSeconds = createdAt
                }
            case .withdraw:
                $0.encryptionKey = Sinch_Push_Sdk_V1beta1_DeviceEncryptionKey()
            }
            $0.installationID = info.installationId
            // Subscribe uses the push platform enum, not the WebSocket enum.
            $0.platform = .ios
            if !info.osVersion.isEmpty {
                $0.osVersion = info.osVersion
            }
            if !info.sdkVersion.isEmpty {
                $0.sdkVersion = info.sdkVersion
            }
            if !info.bundleId.isEmpty {
                $0.bundleID = info.bundleId
            }
            $0.backgroundService = info.backgroundService
        }
    }

    func unsubscribe(_ currentDeviceToken: String) async throws {
        do {
            try await sendUnsubscribe(currentDeviceToken, accessToken: try? authDataSource.currentAccessToken())
        } catch is AuthDataSourceError {
            throw PushRepositoryError.internalError
        } catch let error as PushRepositoryError {
            throw error
        } catch {
            // Preserve explicit logout's existing best-effort result.
            Logger.verbose("Unsubscribe error: \(error.localizedDescription)")
        }
    }

    func confirmUnsubscribe(_ token: String) async throws {
        try await sendUnsubscribe(token, accessToken: authDataSource.currentAccessToken())
    }

    private func sendUnsubscribe(_ token: String, accessToken: String?) async throws {
        guard let client = self.client?.grpcWebClient else { throw PushRepositoryError.internalError }
        let request = Sinch_Push_Sdk_V1beta1_UnsubscribeRequest.with {
            let config = authDataSource.currentConfigID
            if !config.isEmpty { $0.config = config }
            if !token.isEmpty { $0.token = token }
        }
        let headers = metadata.headers(token: accessToken)
        let _: SwiftProtobuf.Google_Protobuf_Empty = try await client.unary(
            path: Path.unsubscribe, request: request, metadata: headers, timeout: Self.callTimeout)
    }

    // Each completion task captures `self`, which keeps the repository alive until it is delivered.
    func sendDeviceToken(token: String,
                         deviceInfo: DeviceInfo?,
                         completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        subscribe(token: token, deviceInfo: deviceInfo) { completion($0.map { _ in () }) }
    }

    func subscribe(token: String, deviceInfo: DeviceInfo?,
                   completion: @escaping @Sendable (Result<String?, Error>) -> Void) {
        subscribe(token: token, deviceInfo: deviceInfo, encryptionKey: .none, completion: completion)
    }

    func subscribe(token: String, deviceInfo: DeviceInfo?, encryptionKey: E2eeSubscribeKey,
                   completion: @escaping @Sendable (Result<String?, Error>) -> Void) {
        // The next identity can replace the token in storage while this task is being scheduled.
        let request = subscription(token: token, deviceInfo: deviceInfo, encryptionKey: encryptionKey)
        let headers = metadata.headers(token: try? authDataSource.currentAccessToken())
        Task {
            do {
                completion(.success(try await subscribe(request: request, headers: headers)))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func unsubscribe(_ currentDeviceToken: String,
                     _ completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        Task {
            do {
                try await self.unsubscribe(currentDeviceToken)
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }
}
