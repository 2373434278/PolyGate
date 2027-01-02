import Foundation
import XCTest
import PolyGateAdapters
import PolyGateCore
import PolyGateDomain

/// 验证 GitHub Bun 运行时更新检查器（冷静期、版本比较、资产摘要与失败关闭）。
final class GitHubBunRuntimeUpdateClientTests: XCTestCase {
    private let fixedNow = ISO8601DateFormatter().date(from: "2027-01-01T00:00:00Z")!
    private var session: URLSession!

    override func setUpWithError() throws {
        UpdateProtocolStub.handler = nil
        UpdateProtocolStub.requests = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UpdateProtocolStub.self]
        session = URLSession(configuration: configuration)
    }

    override func tearDownWithError() throws {
        UpdateProtocolStub.handler = nil
        UpdateProtocolStub.requests = []
        session.invalidateAndCancel()
        session = nil
    }

    private func makeClient(maximumResponseBytes: Int = 2_000_000) -> GitHubBunRuntimeUpdateClient {
        let fixedNow = self.fixedNow
        return GitHubBunRuntimeUpdateClient(
            session: session,
            minimumReleaseAge: 48 * 3600,
            maximumResponseBytes: maximumResponseBytes,
            now: { fixedNow }
        )
    }

    private func releaseData(
        tag: String = "bun-v1.6.0",
        publishedAt: String = "2026-12-29T00:00:00Z",
        draft: Bool? = false,
        prerelease: Bool? = false,
        assets: [[String: Any]]? = nil
    ) -> Data {
        let defaultAssets: [[String: Any]] = [
            ["name": "bun-darwin-aarch64.zip", "size": 67_869_248],
            ["name": "bun-darwin-x64.zip", "size": 72_715_881],
        ]
        var object: [String: Any] = [
            "tag_name": tag,
            "published_at": publishedAt,
            "assets": assets ?? defaultAssets,
        ]
        if let draft {
            object["draft"] = draft
        }
        if let prerelease {
            object["prerelease"] = prerelease
        }
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    private func checksumData(
        arm64: String = String(repeating: "a", count: 64),
        x64: String = String(repeating: "b", count: 64)
    ) -> Data {
        let text = """
        \(arm64)  bun-darwin-aarch64.zip
        \(x64)  bun-darwin-x64.zip
        """
        return Data(text.utf8)
    }

    private func installHandler(
        release: Data,
        checksums: Data = Data(),
        releaseStatus: Int = 200,
        releaseURL: URL? = nil
    ) {
        UpdateProtocolStub.handler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("api.github.com") {
                return (releaseURL ?? request.url, releaseStatus, release)
            }
            return (request.url, 200, checksums)
        }
    }

    private func assertCheckFailed(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("预期更新检查失败", file: file, line: line)
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .updateCheckFailed, file: file, line: line)
            XCTAssertNotNil(error.diagnostic, "更新检查失败必须附带结构化诊断", file: file, line: line)
        } catch {
            XCTFail("预期 RuntimeManagementError，实际 \(error)", file: file, line: line)
        }
    }

    /// 更新版本已过冷静期且摘要完整时应返回带固定 GitHub 地址的更新描述。
    func testLatestRuntimeUpdateReturnsPinnedDescriptorForSettledRelease() async throws {
        let arm64Sum = String(repeating: "A", count: 64)
        let x64Sum = String(repeating: "B", count: 64)
        installHandler(release: releaseData(), checksums: checksumData(arm64: arm64Sum, x64: x64Sum))

        let descriptor = try await makeClient().latestRuntimeUpdate(
            currentVersion: "1.5.0",
            architecture: .arm64
        )

        let unwrapped = try XCTUnwrap(descriptor)
        XCTAssertEqual(unwrapped.plan.version, "1.6.0")
        XCTAssertEqual(unwrapped.plan.arm64.sha256, String(repeating: "a", count: 64))
        XCTAssertEqual(unwrapped.plan.x64.sha256, String(repeating: "b", count: 64))
        XCTAssertEqual(unwrapped.plan.arm64.url.absoluteString,
                       "https://github.com/oven-sh/bun/releases/download/bun-v1.6.0/bun-darwin-aarch64.zip")
        XCTAssertEqual(unwrapped.plan.x64.byteSize, 72_715_881)
        XCTAssertEqual(UpdateProtocolStub.requests.count, 2)
    }

    /// 发布不足冷静期时应返回 nil。
    func testLatestRuntimeUpdateSkipsReleaseInsideSettleWindow() async throws {
        installHandler(
            release: releaseData(publishedAt: "2026-12-31T23:00:00Z"),
            checksums: checksumData()
        )

        let descriptor = try await makeClient().latestRuntimeUpdate(
            currentVersion: "1.5.0",
            architecture: .arm64
        )
        XCTAssertNil(descriptor)
    }

    /// 最新版本不高于当前版本时返回 nil。
    func testLatestRuntimeUpdateReturnsNilWhenNotNewer() async throws {
        installHandler(release: releaseData(tag: "bun-v1.5.0"), checksums: checksumData())

        let descriptor = try await makeClient().latestRuntimeUpdate(
            currentVersion: "1.5.0",
            architecture: .arm64
        )
        XCTAssertNil(descriptor)
    }

    /// draft 与 prerelease 发布必须跳过。
    func testLatestRuntimeUpdateSkipsDraftAndPrerelease() async throws {
        installHandler(release: releaseData(draft: true), checksums: checksumData())
        let draft = try await makeClient().latestRuntimeUpdate(
            currentVersion: "1.5.0",
            architecture: .arm64
        )
        XCTAssertNil(draft)

        installHandler(release: releaseData(prerelease: true), checksums: checksumData())
        let prerelease = try await makeClient().latestRuntimeUpdate(
            currentVersion: "1.5.0",
            architecture: .arm64
        )
        XCTAssertNil(prerelease)
    }

    /// 版本号无法解析为 SemVer 时必须失败关闭，不能与 prerelease 跳过混为一谈。
    func testLatestRuntimeUpdateFailsOnInvalidReleaseVersion() async throws {
        installHandler(release: releaseData(tag: "bun-not-a-version"), checksums: checksumData())

        await assertCheckFailed {
            _ = try await self.makeClient().latestRuntimeUpdate(
                currentVersion: "1.5.0",
                architecture: .arm64
            )
        }
    }

    /// 缺少 SHASUMS256 摘要时应失败关闭。
    func testLatestRuntimeUpdateFailsWhenChecksumsMissingAsset() async throws {
        installHandler(release: releaseData(), checksums: Data("ignored\n".utf8))

        await assertCheckFailed {
            _ = try await self.makeClient().latestRuntimeUpdate(
                currentVersion: "1.5.0",
                architecture: .arm64
            )
        }
    }

    /// HTTP 非 2xx 应失败关闭为 updateCheckFailed。
    func testLatestRuntimeUpdateFailsOnHTTPError() async throws {
        installHandler(release: releaseData(), releaseStatus: 503)

        await assertCheckFailed {
            _ = try await self.makeClient().latestRuntimeUpdate(
                currentVersion: "1.5.0",
                architecture: .arm64
            )
        }
    }

    /// 响应被重定向到不受信任主机时必须拒绝。
    func testLatestRuntimeUpdateRejectsUntrustedRedirectHost() async throws {
        installHandler(
            release: releaseData(),
            checksums: checksumData(),
            releaseURL: URL(string: "https://evil.example/releases/latest")!
        )

        await assertCheckFailed {
            _ = try await self.makeClient().latestRuntimeUpdate(
                currentVersion: "1.5.0",
                architecture: .arm64
            )
        }
    }

    /// GitHub API 的 302 重定向到官方 CDN 主机应被接受。
    func testLatestRuntimeUpdateAcceptsGitHubCDNRedirect() async throws {
        let cdnHosts = [
            "objects.githubusercontent.com",
            "release-assets.githubusercontent.com",
        ]
        for host in cdnHosts {
            installHandler(
                release: releaseData(),
                checksums: checksumData(),
                releaseURL: URL(string: "https://\(host)/github-production-release-asset/123")
            )

            let descriptor = try await makeClient().latestRuntimeUpdate(
                currentVersion: "1.5.0",
                architecture: .arm64
            )
            XCTAssertEqual(descriptor?.plan.version, "1.6.0", "host=\(host)")
        }
    }

    /// Release 元数据缺少 draft 或 prerelease 布尔标志时必须失败关闭。
    func testLatestRuntimeUpdateFailsWhenReleaseFlagsMissing() async throws {
        installHandler(release: releaseData(draft: nil), checksums: checksumData())
        await assertCheckFailed {
            _ = try await self.makeClient().latestRuntimeUpdate(
                currentVersion: "1.5.0",
                architecture: .arm64
            )
        }

        installHandler(release: releaseData(prerelease: nil), checksums: checksumData())
        await assertCheckFailed {
            _ = try await self.makeClient().latestRuntimeUpdate(
                currentVersion: "1.5.0",
                architecture: .arm64
            )
        }
    }

    /// 流式读取响应体超过上限时必须失败关闭。
    func testLatestRuntimeUpdateRejectsOversizedStreamingResponse() async throws {
        installHandler(release: releaseData(), checksums: checksumData())

        await assertCheckFailed {
            _ = try await self.makeClient(maximumResponseBytes: 64).latestRuntimeUpdate(
                currentVersion: "1.5.0",
                architecture: .arm64
            )
        }
    }
}

private final class UpdateProtocolStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (URL?, Int, Data))?
    nonisolated(unsafe) static var requests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.requests.append(request)
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (responseURL, status, data) = handler(request)
        guard let url = responseURL ?? request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: status,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "application/json"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
