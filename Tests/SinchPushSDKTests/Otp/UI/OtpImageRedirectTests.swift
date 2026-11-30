import XCTest
@testable import SinchPushSDK

final class OtpImageRedirectTests: XCTestCase {
    private func redirect(to target: String) async throws -> URLRequest? {
        let initial = try XCTUnwrap(URL(string: "https://cdn.example.com/logo.png"))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: initial)
        let response = try XCTUnwrap(HTTPURLResponse(url: initial, statusCode: 302, httpVersion: nil,
                                                    headerFields: ["Location": target]))
        var redirected = URLRequest(url: try XCTUnwrap(URL(string: target)))
        redirected.setValue("secret", forHTTPHeaderField: "Authorization")
        redirected.setValue("name=value", forHTTPHeaderField: "Cookie")
        return await OtpImageLoader().urlSession(session, task: task, willPerformHTTPRedirection: response,
                                                 newRequest: redirected)
    }

    func testHttpsRedirectContinuesWithCleanRequest() async throws {
        let request = try await redirect(to: "https://other.example.com/a.png")
        XCTAssertEqual(request?.url?.absoluteString, "https://other.example.com/a.png")
        XCTAssertNil(request?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request?.value(forHTTPHeaderField: "Cookie"))
    }

    func testDowngradedAndNonHttpsRedirectsAreCancelled() async throws {
        for target in ["http://localhost:8080/a.png", "http://other.example.com/a.png",
                       "ftp://cdn.example.com/a.png", "file:///etc/hosts", "data:image/png;base64,AAAA"] {
            let request = try await redirect(to: target)
            XCTAssertNil(request, target)
        }
    }

    func testEveryRedirectEnforcesTheSameMediaURLLengthLimit() async throws {
        let base = "https://other.example.com/"
        let limit = base + String(repeating: "x", count: 2_048 - base.utf16.count)
        let accepted = try await redirect(to: limit)
        XCTAssertEqual(accepted?.url?.absoluteString, limit)

        let tooLong = limit + "x"
        let rejected = try await redirect(to: tooLong)
        XCTAssertNil(rejected)
        XCTAssertNil(OtpImageLoader.request(for: try XCTUnwrap(URL(string: tooLong))))
    }

}
