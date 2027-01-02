import XCTest
@testable import PolyGateAdapters

final class GitHubRedirectPolicyDelegateTests: XCTestCase {
    func testRedirectDelegateAllowsGitHubCDNAndRejectsUntrustedTargets() throws {
        let delegate = GitHubRedirectPolicyDelegate(originHost: "github.com")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let initialURL = try XCTUnwrap(URL(string: "https://github.com/releases/latest"))
        let response = try XCTUnwrap(HTTPURLResponse(
            url: initialURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        ))
        let task = session.dataTask(with: initialURL)

        func decision(for target: String) throws -> (accepted: URLRequest?, rejected: Bool) {
            var accepted: URLRequest?
            let request = URLRequest(url: try XCTUnwrap(URL(string: target)))
            delegate.urlSession(
                session,
                task: task,
                willPerformHTTPRedirection: response,
                newRequest: request
            ) { accepted = $0 }
            return (accepted, delegate.didRejectUntrustedRedirect)
        }

        let trusted = try decision(for: "https://release-assets.githubusercontent.com/file.zip")
        XCTAssertEqual(trusted.accepted?.url?.host, "release-assets.githubusercontent.com")
        XCTAssertFalse(trusted.rejected)

        let untrustedHost = try decision(for: "https://evil.example/file.zip")
        XCTAssertNil(untrustedHost.accepted)
        XCTAssertTrue(untrustedHost.rejected)

        let insecureScheme = try decision(for: "http://github.com/file.zip")
        XCTAssertNil(insecureScheme.accepted)
        XCTAssertTrue(insecureScheme.rejected)
    }
}
