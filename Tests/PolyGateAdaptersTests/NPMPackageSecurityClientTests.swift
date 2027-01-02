import Foundation
import XCTest
import PolyGateAdapters
import PolyGateCore
import PolyGateDomain

/// 验证 npm 依赖安全检查器（冷静期、弃用、安全公告、失败关闭）。
final class NPMPackageSecurityClientTests: XCTestCase {
    private let package = "@example/polygate-plugin-foo"
    private let version = "1.2.3"
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
    private var session: URLSession!

    override func setUpWithError() throws {
        SecurityProtocolStub.handler = nil
        SecurityProtocolStub.requests = []
        SecurityProtocolStub.responseURL = nil
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SecurityProtocolStub.self]
        session = URLSession(configuration: configuration)
    }

    override func tearDownWithError() throws {
        SecurityProtocolStub.handler = nil
        SecurityProtocolStub.requests = []
        SecurityProtocolStub.responseURL = nil
        session.invalidateAndCancel()
        session = nil
    }

    private func makeClient(
        maximumResponseBytes: Int = 2 * 1024 * 1024,
        maximumMetadataResponseBytes: Int = 32 * 1024 * 1024,
        registryBaseURL: URL? = URL(string: "https://registry.npmjs.org")
    ) -> NPMPackageSecurityClient {
        let fixedNow = self.fixedNow
        return NPMPackageSecurityClient(
            session: session,
            registryBaseURL: registryBaseURL,
            minimumReleaseAge: 48 * 60 * 60,
            timeout: 5,
            maximumResponseBytes: maximumResponseBytes,
            maximumMetadataResponseBytes: maximumMetadataResponseBytes,
            now: { fixedNow }
        )
    }

    private func metadataData(publishedAt: Date, deprecated: Any? = nil, includeVersion: Bool = true) -> Data {
        let formatter = ISO8601DateFormatter()
        var versionInfo: [String: Any] = [:]
        if let deprecated {
            versionInfo["deprecated"] = deprecated
        }
        var versions: [String: Any] = [:]
        if includeVersion {
            versions[version] = versionInfo
        }
        let object: [String: Any] = [
            "versions": versions,
            "time": [version: formatter.string(from: publishedAt)],
        ]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    private func installHandler(
        metadata: Data,
        advisories: Data = Data("{}".utf8),
        metadataStatus: Int = 200,
        advisoryStatus: Int = 200
    ) {
        SecurityProtocolStub.handler = { request in
            if request.httpMethod == "POST" {
                return (advisoryStatus, ["Content-Type": "application/json"], advisories)
            }
            return (metadataStatus, ["Content-Type": "application/json"], metadata)
        }
    }

    private func assertRejected(
        diagnostic: RuntimeFailureDiagnostic? = nil,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("预期安全检查拒绝", file: file, line: line)
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .pluginSecurityRejected, file: file, line: line)
            if let diagnostic {
                XCTAssertEqual(error.diagnostic, diagnostic, file: file, line: line)
            }
        } catch {
            XCTFail("预期 PluginManagementError，实际 \(error)", file: file, line: line)
        }
    }

    private func assertCheckFailed(
        diagnostic: RuntimeFailureDiagnostic? = nil,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("预期安全检查失败", file: file, line: line)
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .pluginSecurityCheckFailed, file: file, line: line)
            if let diagnostic {
                XCTAssertEqual(error.diagnostic, diagnostic, file: file, line: line)
            }
        } catch {
            XCTFail("预期 PluginManagementError，实际 \(error)", file: file, line: line)
        }
    }

    /// 发布时间足够久且无安全公告时通过，并并行请求元数据与 advisories。
    func testVerifyPackageSucceedsForOldVersionWithoutAdvisories() async throws {
        installHandler(metadata: metadataData(publishedAt: fixedNow.addingTimeInterval(-72 * 3600)))

        try await makeClient().verifyPackage(package: package, version: version)

        XCTAssertEqual(SecurityProtocolStub.requests.count, 2)
        let methods = Set(SecurityProtocolStub.requests.compactMap(\.httpMethod))
        XCTAssertEqual(methods, ["GET", "POST"])
        XCTAssertTrue(
            SecurityProtocolStub.requests.contains { request in
                request.httpMethod == "POST"
                    && request.url?.path.hasSuffix("/-/npm/v1/security/advisories/bulk") == true
            }
        )
        XCTAssertTrue(
            SecurityProtocolStub.requests.contains { request in
                request.httpMethod == "GET"
                    && request.url?.path.hasSuffix("/@example/polygate-plugin-foo") == true
            }
        )
    }

    /// 发布时间不足 48 小时冷静期应拒绝（公告请求可并行发出，但结果不采用）。
    func testVerifyPackageRejectsVersionInsideReleaseSettleWindow() async throws {
        installHandler(metadata: metadataData(publishedAt: fixedNow.addingTimeInterval(-3_600)))

        await assertRejected(diagnostic: .securityPolicyRejected) {
            try await self.makeClient().verifyPackage(package: self.package, version: self.version)
        }
        XCTAssertEqual(SecurityProtocolStub.requests.count, 2)
    }

    /// 被弃用的版本应拒绝。
    func testVerifyPackageRejectsDeprecatedVersion() async throws {
        installHandler(
            metadata: metadataData(
                publishedAt: fixedNow.addingTimeInterval(-72 * 3600),
                deprecated: "do not use"
            )
        )

        await assertRejected(diagnostic: .securityPolicyRejected) {
            try await self.makeClient().verifyPackage(package: self.package, version: self.version)
        }
    }

    /// registry 中不存在的版本应拒绝。
    func testVerifyPackageRejectsMissingVersion() async throws {
        installHandler(
            metadata: metadataData(
                publishedAt: fixedNow.addingTimeInterval(-72 * 3600),
                includeVersion: false
            )
        )

        await assertRejected(diagnostic: .versionNotFound) {
            try await self.makeClient().verifyPackage(package: self.package, version: self.version)
        }
    }

    /// advisories 命中任一公告应拒绝。
    func testVerifyPackageRejectsAdvisoryHit() async throws {
        let advisories = Data("""
        {"@example/polygate-plugin-foo":[{"title":"malware","severity":"high"}]}
        """.utf8)
        installHandler(
            metadata: metadataData(publishedAt: fixedNow.addingTimeInterval(-72 * 3600)),
            advisories: advisories
        )

        do {
            try await makeClient().verifyPackage(package: package, version: version)
            XCTFail("命中公告应拒绝")
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .pluginSecurityRejected)
            XCTAssertEqual(error.diagnostic, .securityPolicyRejected)
            XCTAssertTrue(error.message.contains("malware"))
        }
    }

    /// HTTP 非 2xx 应映射为安全检查失败而非策略拒绝。
    func testVerifyPackageMapsHTTPFailureToSecurityCheckFailed() async throws {
        installHandler(
            metadata: metadataData(publishedAt: fixedNow.addingTimeInterval(-72 * 3600)),
            metadataStatus: 503
        )

        await assertCheckFailed(diagnostic: .httpError) {
            try await self.makeClient().verifyPackage(package: self.package, version: self.version)
        }
    }

    /// 元数据 404 应映射为包不存在诊断。
    func testVerifyPackageMapsNotFoundToPackageNotFoundDiagnostic() async throws {
        installHandler(
            metadata: metadataData(publishedAt: fixedNow.addingTimeInterval(-72 * 3600)),
            metadataStatus: 404
        )

        await assertCheckFailed(diagnostic: .packageNotFound) {
            try await self.makeClient().verifyPackage(package: self.package, version: self.version)
        }
    }

    /// 元数据超过配置上限时必须失败关闭。
    func testVerifyPackageRejectsOversizedMetadataResponse() async throws {
        let large = Data(repeating: 0x20, count: 512)
        installHandler(metadata: large)
        let client = makeClient(maximumMetadataResponseBytes: 64)

        await assertCheckFailed(diagnostic: .sizeLimitExceeded) {
            try await client.verifyPackage(package: self.package, version: self.version)
        }
    }

    /// 仅接受 HTTPS registry，HTTP 地址必须失败关闭。
    func testVerifyPackageRejectsHTTPRegistryBaseURL() async throws {
        installHandler(metadata: metadataData(publishedAt: fixedNow.addingTimeInterval(-72 * 3600)))
        let client = makeClient(registryBaseURL: URL(string: "http://registry.npmjs.org"))

        await assertCheckFailed(diagnostic: .untrustedSource) {
            try await client.verifyPackage(package: self.package, version: self.version)
        }
        XCTAssertTrue(SecurityProtocolStub.requests.isEmpty)
    }

    /// registry 基地址尾斜杠不应产生双斜杠请求路径。
    func testVerifyPackageNormalizesTrailingSlashInRegistryBaseURL() async throws {
        installHandler(metadata: metadataData(publishedAt: fixedNow.addingTimeInterval(-72 * 3600)))
        let client = makeClient(registryBaseURL: URL(string: "https://registry.npmjs.org/"))

        try await client.verifyPackage(package: package, version: version)

        XCTAssertEqual(SecurityProtocolStub.requests.count, 2)
        for request in SecurityProtocolStub.requests {
            XCTAssertFalse(request.url?.path.contains("//") ?? true)
        }
    }

    /// 响应最终主机不同于 registry 时必须失败关闭，防止重定向绕过信任边界。
    func testVerifyPackageRejectsUntrustedRedirectHost() async throws {
        installHandler(metadata: metadataData(publishedAt: fixedNow.addingTimeInterval(-72 * 3600)))
        SecurityProtocolStub.responseURL = URL(string: "https://evil.example")

        await assertCheckFailed(diagnostic: .untrustedSource) {
            try await self.makeClient().verifyPackage(package: self.package, version: self.version)
        }
    }

    /// 最终 URL 降级为 http 时必须失败关闭，防止重定向绕过传输安全要求。
    func testVerifyPackageRejectsHTTPSDowngradeRedirect() async throws {
        installHandler(metadata: metadataData(publishedAt: fixedNow.addingTimeInterval(-72 * 3600)))
        SecurityProtocolStub.responseURL = URL(string: "http://registry.npmjs.org")

        await assertCheckFailed(diagnostic: .untrustedSource) {
            try await self.makeClient().verifyPackage(package: self.package, version: self.version)
        }
    }

    /// 非字符串的 deprecated 字段表示已弃用时也必须拒绝。
    func testVerifyPackageRejectsNonStringDeprecatedMarker() async throws {
        installHandler(
            metadata: metadataData(
                publishedAt: fixedNow.addingTimeInterval(-72 * 3600),
                deprecated: true as Any
            )
        )

        await assertRejected {
            try await self.makeClient().verifyPackage(package: self.package, version: self.version)
        }
    }

    /// 布尔 false 是 registry 表示“未弃用”的常见写法，不得误拒绝。
    func testVerifyPackageAllowsBooleanFalseDeprecatedMarker() async throws {
        installHandler(
            metadata: metadataData(
                publishedAt: fixedNow.addingTimeInterval(-72 * 3600),
                deprecated: false as Any
            )
        )

        try await makeClient().verifyPackage(package: package, version: version)
    }

    /// 公告响应结构不符合协议时必须失败关闭，不能当作无公告通过。
    func testVerifyPackageRejectsMalformedAdvisoriesShape() async throws {
        installHandler(
            metadata: metadataData(publishedAt: fixedNow.addingTimeInterval(-72 * 3600)),
            advisories: Data("{\"@example/polygate-plugin-foo\":\"not-an-array\"}".utf8)
        )

        await assertCheckFailed {
            try await self.makeClient().verifyPackage(package: self.package, version: self.version)
        }
    }

    /// 包元数据允许使用独立上限：超过公告上限但低于元数据上限仍应成功。
    func testVerifyPackageAllowsMetadataAboveAdvisoryLimit() async throws {
        var metadata = metadataData(publishedAt: fixedNow.addingTimeInterval(-72 * 3600))
        metadata.append(Data(repeating: 0x20, count: 512))
        installHandler(metadata: metadata, advisories: Data("{}".utf8))
        let client = makeClient(maximumResponseBytes: 64, maximumMetadataResponseBytes: 4096)

        try await client.verifyPackage(package: package, version: version)
        XCTAssertEqual(SecurityProtocolStub.requests.count, 2)
    }
}

private final class SecurityProtocolStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, [String: String], Data))?
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var responseURL: URL?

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
        let (status, headers, data) = handler(request)
        guard let url = Self.responseURL ?? request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: status,
                  httpVersion: "HTTP/1.1",
                  headerFields: headers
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
