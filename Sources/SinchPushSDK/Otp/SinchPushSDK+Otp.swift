import Foundation
import UIKit

extension AuthModel {
    /// The same claims identify a user for the relay and OTP. Token refresh must preserve this owner.
    var otpOwnerKey: String? {
        guard let claims = RelayJWTClaims(token: accessToken),
              let userID = claims.userID, let appID = claims.appID else { return nil }
        return "\(appID)|\(claims.projectID ?? projectID)|\(userID)"
    }
}

extension SinchPushSDK {
    @MainActor
    func makeOtpCoordinator() -> OtpCoordinator {
        let session: OtpSessionProvider = { [weak self] in
            await MainActor.run {
                guard let session = self?.otpSession, session.isCurrent() else { return nil }
                return session
            }
        }
        return OtpCoordinator(.init(
            server: { await session().map { GrpcOtpServerAPI(session: $0) } },
            templates: OtpTemplateRepository(session: session, fetcher: { GrpcOtpTemplateFetcher(session: $0) },
                                             cache: OtpTemplateCache()),
            presenter: OtpPresenterRouter(window: OtpWindowPresenter()),
            notifications: OtpDeliveredNotificationRemover(),
            now: Date.init,
            isAppActive: { UIApplication.shared.applicationState == .active },
            emit: { [otpEvents] in otpEvents.emit($0) },
            timer: TaskOtpTimer(),
            subscriberId: { [weak self] in
                guard let identity = self?.otpSession?.authDataSource.identityHashValue else { return nil }
                return self?.pushNotificationHandler.subscriberId(for: identity)
            },
            onEnabledChanged: { [weak self] in self?.setRelayOtpIntakeEnabled($0) }))
    }

    @MainActor
    func setOtpSession(config: SinchSDKConfig.AppConfig, auth: AuthDataSource, isCurrent: @escaping @Sendable () -> Bool) {
        guard isCurrent() else { return }
        guard let model = auth.currentAuthorization, let owner = model.otpOwnerKey,
              let endpoint = DefaultPushAPIClient.baseURL(region: config.region) else {
            if otpSession != nil { retireOtpSession() }
            return
        }
        if let previous = otpSession, previous.ownerKey != owner || previous.client.baseURL != endpoint {
            retireOtpSession()
            guard isCurrent() else { return }
        }
        // Same-owner work may finish through the previous binding, even while a new login generation is issued.
        let counter = otpSessionCounter
        let sessionGeneration = counter.withLock { $0 }
        let isCurrentSession: @Sendable () -> Bool = { counter.withLock { $0 } == sessionGeneration }
        // Subscription and reporting have their own compatibility policy for native gRPC. OTP requires status.
        otpSession = OtpPushSession(authDataSource: auth, client: GrpcWebClient(baseURL: endpoint),
                                    projectId: model.projectID, ownerKey: owner,
                                    metadata: StandardMetadata(locale: config.locale), isCurrent: isCurrentSession)
        otpCoordinator.sessionSet(ownerKey: owner, isCurrent: isCurrentSession)
    }

    @MainActor
    func retireOtpSession() {
        otpSessionCounter.withLock { $0 += 1 }
        otpSession = nil
        otpCoordinator.identityChanged()
    }
}
