import SinchPushSDKNotificationExtension
import XCTest

@testable import SinchPushSDK

private final class FakeTemplateFetcher: OtpTemplateFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String?] = []
    var response: OtpTemplate?
    var error: Error?
    var delay: Duration?

    var callIds: [String?] { lock.withLock { calls } }
    var callCount: Int { lock.withLock { calls.count } }

    func fetchTemplate(templateId: String?) async throws -> OtpTemplate {
        lock.withLock { calls.append(templateId) }
        if let delay { try await Task.sleep(for: delay) }
        if let error { throw error }
        return response ?? OtpTemplate.builtInDefault
    }
}

final class OtpTemplateRepositoryTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var cache: OtpTemplateCache!
    private var fetcher: FakeTemplateFetcher!

    override func setUp() {
        super.setUp()
        suite = "otp-template-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        cache = OtpTemplateCache(defaults: defaults)
        fetcher = FakeTemplateFetcher()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private let scope = OtpTemplateScope(endpoint: "https://grpc.eu1", projectId: "project-1")

    private func session(_ scope: OtpTemplateScope) -> OtpPushSession {
        OtpPushSession(authDataSource: ReportTestAuthDataSource(), client: GrpcWebClient(baseURL: URL(string: scope.endpoint)!),
                       projectId: scope.projectId)
    }

    private func repository(timeout: Duration = .seconds(3), scope: OtpTemplateScope? = nil) -> OtpTemplateRepository {
        let fetcher = self.fetcher!
        let session = session(scope ?? self.scope)
        return OtpTemplateRepository(session: { session }, fetcher: { _ in fetcher }, cache: cache, timeout: timeout)
    }

    private func template(id: String = "brand", version: UInt32, title: String = "Title") -> OtpTemplate {
        var value = OtpTemplate.builtInDefault
        value.templateId = id
        value.version = version
        value.title = title
        return value
    }

    func testTheDefaultTimeoutIsThreeSeconds() {
        XCTAssertEqual(OtpTemplateRepository.fetchTimeout, .seconds(3))
    }

    func testACachedEntryOfTheSameVersionNeedsNoCall() async {
        cache.store(template(version: 2), for: "brand", scope: scope)
        let (resolved, source) = await repository().resolve(templateId: "brand", pushedVersion: 2)
        XCTAssertEqual(resolved.version, 2)
        XCTAssertEqual(source, .cache)
        XCTAssertEqual(fetcher.callCount, 0)
    }

    func testANewerCachedEntryNeedsNoCall() async {
        cache.store(template(version: 5), for: "brand", scope: scope)
        let (resolved, source) = await repository().resolve(templateId: "brand", pushedVersion: 3)
        XCTAssertEqual(resolved.version, 5)
        XCTAssertEqual(source, .cache)
        XCTAssertEqual(fetcher.callCount, 0)
    }

    func testAnOlderCachedEntryFetchesOnceAndReplacesTheEntry() async {
        cache.store(template(version: 1, title: "Old"), for: "brand", scope: scope)
        fetcher.response = template(version: 2, title: "New")
        let (resolved, source) = await repository().resolve(templateId: "brand", pushedVersion: 2)
        XCTAssertEqual(resolved.title, "New")
        XCTAssertEqual(source, .network)
        XCTAssertEqual(fetcher.callIds, ["brand"])
        XCTAssertEqual(cache.entry(for: "brand", scope: scope)?.title, "New")
    }

    func testAMissFetchesAndStores() async {
        fetcher.response = template(version: 1)
        let (_, source) = await repository().resolve(templateId: "brand", pushedVersion: 1)
        XCTAssertEqual(source, .network)
        XCTAssertEqual(fetcher.callCount, 1)
        XCTAssertNotNil(cache.entry(for: "brand", scope: scope))
    }

    func testNoPushedVersionWithACachedEntryNeedsNoCall() async {
        cache.store(template(version: 1), for: "brand", scope: scope)
        let (_, source) = await repository().resolve(templateId: "brand", pushedVersion: nil)
        XCTAssertEqual(source, .cache)
        XCTAssertEqual(fetcher.callCount, 0)
    }

    func testNoPushedVersionAndNoEntryFetches() async {
        fetcher.response = template(version: 1)
        let (_, source) = await repository().resolve(templateId: "brand", pushedVersion: nil)
        XCTAssertEqual(source, .network)
        XCTAssertEqual(fetcher.callCount, 1)
    }

    func testAnAbsentIdIsCachedAsDefaultAndAsksForTheDefault() async {
        fetcher.response = template(id: "default", version: 1)
        _ = await repository().resolve(templateId: nil, pushedVersion: nil)
        XCTAssertEqual(fetcher.callIds.count, 1)
        XCTAssertNil(fetcher.callIds[0])
        XCTAssertNotNil(cache.entry(for: nil, scope: scope))
        XCTAssertNotNil(cache.entry(for: "default", scope: scope))
        let (_, source) = await repository().resolve(templateId: nil, pushedVersion: nil)
        XCTAssertEqual(source, .cache)
        XCTAssertEqual(fetcher.callCount, 1)
    }

    func testAFailureWithAStaleEntryUsesTheEntry() async {
        cache.store(template(version: 1, title: "Stale"), for: "brand", scope: scope)
        fetcher.error = OtpTemplateFetchError.failed("rpc_unavailable")
        let (resolved, source) = await repository().resolve(templateId: "brand", pushedVersion: 4)
        XCTAssertEqual(resolved.title, "Stale")
        XCTAssertEqual(source, .staleAfterFailure("rpc_unavailable"))
        XCTAssertEqual(cache.entry(for: "brand", scope: scope)?.version, 1)
    }

    func testAFailureWithNoEntryUsesTheBuiltInDefault() async {
        fetcher.error = OtpTemplateFetchError.failed("rpc_unavailable")
        let (resolved, source) = await repository().resolve(templateId: "brand", pushedVersion: 1)
        XCTAssertEqual(resolved, OtpTemplate.builtInDefault)
        XCTAssertEqual(source, .defaultAfterFailure("rpc_unavailable"))
        XCTAssertNil(cache.entry(for: "brand", scope: scope))
    }

    func testASlowFetchTimesOutAndFallsBack() async {
        cache.store(template(version: 1, title: "Stale"), for: "brand", scope: scope)
        fetcher.delay = .seconds(30)
        fetcher.response = template(version: 9)
        let started = ContinuousClock.now
        let (resolved, source) = await repository(timeout: .milliseconds(100)).resolve(templateId: "brand", pushedVersion: 9)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        XCTAssertEqual(resolved.title, "Stale")
        XCTAssertEqual(source, .staleAfterFailure("timeout"))
    }

    func testNoFetcherFallsBackToTheDefault() async {
        let session = session(scope)
        let repo = OtpTemplateRepository(session: { session }, fetcher: { _ in nil }, cache: cache)
        let (resolved, source) = await repo.resolve(templateId: "brand", pushedVersion: 1)
        XCTAssertEqual(resolved, OtpTemplate.builtInDefault)
        XCTAssertEqual(source, .defaultAfterFailure("no_session"))
    }

    func testAFetchedTemplateIsSanitized() async {
        var bad = template(version: 2)
        bad.backgroundColor = "red"
        bad.title = ""
        fetcher.response = bad
        let (resolved, _) = await repository().resolve(templateId: "brand", pushedVersion: 2)
        XCTAssertEqual(resolved.backgroundColor, OtpTemplate.builtInDefault.backgroundColor)
        XCTAssertEqual(resolved.title, OtpTemplate.builtInDefault.title)
        XCTAssertEqual(cache.entry(for: "brand", scope: scope)?.backgroundColor, OtpTemplate.builtInDefault.backgroundColor)
    }

    func testClearEmptiesTheCache() async {
        cache.store(template(version: 1), for: "brand", scope: scope)
        repository().clear()
        XCTAssertNil(cache.entry(for: "brand", scope: scope))
        XCTAssertNil(defaults.data(forKey: "com.sinch.push.otp.templates"))
    }

    func testTheCachePersistsAcrossInstances() {
        cache.store(template(version: 3), for: "brand", scope: scope)
        XCTAssertEqual(OtpTemplateCache(defaults: defaults).entry(for: "brand", scope: scope)?.version, 3)
    }

    func testNoSessionScopeUsesTheDefaultWithoutAFetch() async {
        let fetcher = self.fetcher!
        let repo = OtpTemplateRepository(session: { nil }, fetcher: { _ in fetcher }, cache: cache)
        let (resolved, source) = await repo.resolve(templateId: "brand", pushedVersion: 1)
        XCTAssertEqual(resolved, OtpTemplate.builtInDefault)
        XCTAssertEqual(source, .defaultAfterFailure("no_session"))
        XCTAssertEqual(fetcher.callCount, 0)
    }

    func testOneResolveAsksForTheSessionOnceAndFetchesWithThatSession() async {
        let first = session(scope)
        let second = session(OtpTemplateScope(endpoint: "https://other:443", projectId: "project-2"))
        let provider = SessionSequence([first, second])
        let used = SharedBox<[String]>([])
        let fetcher = self.fetcher!
        fetcher.response = template(version: 1)
        let repo = OtpTemplateRepository(
            session: { provider.next() },
            fetcher: { session in
                used.value.append(session.projectId)
                return fetcher
            }, cache: cache)

        _ = await repo.resolve(templateId: "brand", pushedVersion: nil)

        XCTAssertEqual(provider.calls, 1)
        XCTAssertEqual(used.value, ["project-1"])
        XCTAssertNotNil(cache.entry(for: "brand", scope: scope))
        XCTAssertNil(cache.entry(for: "brand", scope: OtpTemplateScope(endpoint: "https://other:443", projectId: "project-2")))
    }

    func testTheSessionScopeIsThePushRpcEndpointNotTheReportURL() {
        let region = Region.custom(host: "chat.local", pushAPIHost: "https://push.local:8443", port: 9999,
                                   isSecure: true)
        XCTAssertEqual(DefaultPushAPIClient.baseURL(region: region)?.absoluteString, "https://push.local:8443")
        XCTAssertEqual(DefaultPushAPIClient.baseURL(region: .EU1)?.absoluteString, "https://\(Region.EU1.pushAPIHost)")
    }

    func testTheSameIdUnderTwoEndpointsIsTwoEntriesAndTwoFetches() async {
        fetcher.response = template(version: 1)
        let other = OtpTemplateScope(endpoint: "https://grpc.us1", projectId: "project-1")
        _ = await repository().resolve(templateId: "brand", pushedVersion: nil)
        let (_, source) = await repository(scope: other).resolve(templateId: "brand", pushedVersion: nil)
        XCTAssertEqual(source, .network)
        XCTAssertEqual(fetcher.callCount, 2)
        XCTAssertNotNil(cache.entry(for: "brand", scope: scope))
        XCTAssertNotNil(cache.entry(for: "brand", scope: other))
    }

    func testTheSameIdUnderTwoProjectsIsTwoEntriesAndTwoFetches() async {
        fetcher.response = template(version: 1)
        let other = OtpTemplateScope(endpoint: "https://grpc.eu1", projectId: "project-2")
        _ = await repository().resolve(templateId: "brand", pushedVersion: nil)
        let (_, source) = await repository(scope: other).resolve(templateId: "brand", pushedVersion: nil)
        XCTAssertEqual(source, .network)
        XCTAssertEqual(fetcher.callCount, 2)
    }

    func testTheSameTripleIsACacheHit() async {
        fetcher.response = template(version: 1)
        _ = await repository().resolve(templateId: "brand", pushedVersion: nil)
        let (_, source) = await repository().resolve(templateId: "brand", pushedVersion: nil)
        XCTAssertEqual(source, .cache)
        XCTAssertEqual(fetcher.callCount, 1)
    }

    func testAnEntryUnderTheBareIdIsNotFound() async throws {
        let legacy = try JSONEncoder().encode(["brand": template(version: 9)])
        defaults.set(legacy, forKey: "com.sinch.push.otp.templates")
        fetcher.response = template(version: 1)
        let (_, source) = await repository().resolve(templateId: "brand", pushedVersion: nil)
        XCTAssertEqual(source, .network)
    }

    func testTheRequestLeavesAnAbsentIdAbsent() {
        XCTAssertFalse(GrpcOtpTemplateFetcher.request(templateId: nil).hasTemplateID)
        XCTAssertEqual(GrpcOtpTemplateFetcher.request(templateId: "brand").templateID, "brand")
    }
}

private final class SessionSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [OtpPushSession]
    private(set) var calls = 0

    init(_ sessions: [OtpPushSession]) { self.sessions = sessions }

    func next() -> OtpPushSession? {
        lock.withLock {
            calls += 1
            return sessions.isEmpty ? nil : sessions.removeFirst()
        }
    }
}
