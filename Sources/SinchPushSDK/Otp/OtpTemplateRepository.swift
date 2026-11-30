import Foundation

/// What an OTP call to sinch-push needs: the signed-in session and the push transport.
struct OtpPushSession: Sendable {
    let authDataSource: AuthDataSource
    let client: GrpcWebClient
    /// The push RPC endpoint of the session's client (what `GetOtpTemplate` connects to) and the project of its
    /// token: the template cache scope.
    var endpoint: String { client.baseURL.absoluteString }
    var projectId = ""
    /// `appId|projectId|userId` of the session (the relay's session owner key); `nil` when the token has no claims.
    var ownerKey: String?
    var metadata = StandardMetadata()
    var isCurrent: @Sendable () -> Bool = { true }

    var templateScope: OtpTemplateScope { OtpTemplateScope(endpoint: endpoint, projectId: projectId) }
}

/// Which backend a cached template belongs to: the same template id under another push endpoint or project is
/// another template.
struct OtpTemplateScope: Sendable, Equatable {
    let endpoint: String
    let projectId: String
}

/// Gives the current push session, restoring it first when the process started without `setIdentity`
/// (a cold launch from a notification tap). `nil` when there is no session at all.
typealias OtpSessionProvider = @Sendable () async -> OtpPushSession?

enum OtpTemplateFetchError: Error, Sendable, Equatable {
    case noSession
    case timeout
    case failed(String)

    /// A short reason for `OtpTemplateSource`; never carries the code or the result.
    var reason: String {
        switch self {
        case .noSession: "no_session"
        case .timeout: "timeout"
        case .failed(let detail): detail
        }
    }
}

protocol OtpTemplateFetching: Sendable {
    /// `nil` asks for the project's default template. Throws `OtpTemplateFetchError`.
    func fetchTemplate(templateId: String?) async throws -> OtpTemplate
}

/// `SdkService.GetOtpTemplate` over the push gRPC client, with the same auth metadata as `ReportEvents` (D4).
final class GrpcOtpTemplateFetcher: OtpTemplateFetching, @unchecked Sendable {
    private let session: OtpPushSession
    private let callTimeout: Duration?

    /// - Parameters:
    ///   - session: the one session this fetcher signs, refreshes and connects with.
    ///   - callTimeout: the gRPC deadline of one call. The repository bounds the whole fetch as well.
    init(session: OtpPushSession, callTimeout: Duration? = OtpTemplateRepository.fetchTimeout) {
        self.session = session
        self.callTimeout = callTimeout
    }

    func fetchTemplate(templateId: String?) async throws -> OtpTemplate {
        guard let owner = session.ownerKey else { throw OtpTemplateFetchError.noSession }
        do {
            let response: Sinch_Push_Sdk_V1beta1_GetOtpTemplateResponse = try await GrpcOtpServerAPI(
                session: session, callTimeout: callTimeout
            ).perform(path: "GetOtpTemplate", request: Self.request(templateId: templateId), owner: owner)
            return OtpTemplate(response: response)
        } catch let error as GrpcWebError {
            if let status = error.grpcStatusCode {
                throw OtpTemplateFetchError.failed("rpc_\(GrpcOtpServerAPI.statusReason(status))")
            }
            if case .missingStatus = error { throw OtpTemplateFetchError.failed("missing_grpc_status") }
            throw OtpTemplateFetchError.failed("transport")
        } catch {
            throw OtpTemplateFetchError.failed("session_or_auth")
        }
    }

    /// An absent id stays absent on the wire (`optional template_id`): the project's default template.
    static func request(templateId: String?) -> Sinch_Push_Sdk_V1beta1_GetOtpTemplateRequest {
        Sinch_Push_Sdk_V1beta1_GetOtpTemplateRequest.with {
            if let templateId, !templateId.isEmpty { $0.templateID = templateId }
        }
    }
}

/// The persisted templates by id (D7): `UserDefaults` JSON, no TTL. An absent id is stored as `default`.
final class OtpTemplateCache: @unchecked Sendable {
    static let defaultsKey = "com.sinch.push.otp.templates"
    static let defaultId = "default"

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func entry(for templateId: String?, scope: OtpTemplateScope) -> OtpTemplate? {
        lock.withLock { load()[Self.key(templateId, scope)] }
    }

    func store(_ template: OtpTemplate, for templateId: String?, scope: OtpTemplateScope) {
        lock.withLock {
            var all = load()
            all[Self.key(templateId, scope)] = template
            save(all)
        }
    }

    func clear() {
        lock.withLock { defaults.removeObject(forKey: Self.defaultsKey) }
    }

    private static func key(_ templateId: String?, _ scope: OtpTemplateScope) -> String {
        let id = (templateId?.isEmpty ?? true) ? defaultId : (templateId ?? defaultId)
        return [scope.endpoint, scope.projectId, id].joined(separator: "\u{1F}")
    }

    private func load() -> [String: OtpTemplate] {
        guard let data = defaults.data(forKey: Self.defaultsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: OtpTemplate].self, from: data)) ?? [:]
    }

    private func save(_ templates: [String: OtpTemplate]) {
        guard let data = try? JSONEncoder().encode(templates) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

/// Resolves the template of a request (D7, deviation 4): cache first, one fetch on a miss or an older version, the
/// stale entry and then the built-in default when the fetch fails.
final class OtpTemplateRepository: @unchecked Sendable {
    /// The bound on one fetch.
    static let fetchTimeout: Duration = .seconds(3)

    private let session: OtpSessionProvider
    private let makeFetcher: @Sendable (OtpPushSession) -> OtpTemplateFetching?
    private let cache: OtpTemplateCache
    private let timeout: Duration

    /// - Parameters:
    ///   - session: asked once per `resolve`. `nil` (no session) means nothing can be cached or fetched, so the
    ///     built-in default is used. The cache key and the fetch both use that one session.
    ///   - fetcher: builds the fetcher for that session.
    init(session: @escaping OtpSessionProvider,
         fetcher: @escaping @Sendable (OtpPushSession) -> OtpTemplateFetching?, cache: OtpTemplateCache,
         timeout: Duration = OtpTemplateRepository.fetchTimeout) {
        self.session = session
        self.makeFetcher = fetcher
        self.cache = cache
        self.timeout = timeout
    }

    func resolve(templateId: String?, pushedVersion: UInt32?) async -> (OtpTemplate, OtpTemplateSource) {
        guard let captured = await session() else {
            return (OtpTemplate.builtInDefault, .defaultAfterFailure(OtpTemplateFetchError.noSession.reason))
        }
        let scope = captured.templateScope
        let cached = cache.entry(for: templateId, scope: scope)
        if let cached, pushedVersion.map({ cached.version >= $0 }) ?? true {
            return (cached, .cache)
        }
        do {
            let fetched = try await fetch(templateId: templateId, session: captured).sanitized()
            cache.store(fetched, for: templateId, scope: scope)
            return (fetched, .network)
        } catch {
            let reason = (error as? OtpTemplateFetchError)?.reason ?? "failed"
            if let cached { return (cached, .staleAfterFailure(reason)) }
            return (OtpTemplate.builtInDefault, .defaultAfterFailure(reason))
        }
    }

    func clear() {
        cache.clear()
    }

    private func fetch(templateId: String?, session: OtpPushSession) async throws -> OtpTemplate {
        guard let fetcher = makeFetcher(session) else { throw OtpTemplateFetchError.noSession }
        let limit = timeout
        return try await withThrowingTaskGroup(of: OtpTemplate.self) { group in
            group.addTask { try await fetcher.fetchTemplate(templateId: templateId) }
            group.addTask {
                try await Task.sleep(for: limit)
                throw OtpTemplateFetchError.timeout
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw OtpTemplateFetchError.timeout }
            return first
        }
    }
}
