import Foundation
import XCTest
import PolyGateCore
import PolyGateDomain
@testable import PolyGateAdapters

private struct UpdateStubResponse {
    let statusCode: Int
    let headers: [String: String]
    let data: Data
}

private final class UpdateStubHandlerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((URLRequest) -> UpdateStubResponse)?

    func install(_ handler: @escaping (URLRequest) -> UpdateStubResponse) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    func currentHandler() -> ((URLRequest) -> UpdateStubResponse)? {
        lock.lock()
        defer { lock.unlock() }
        return handler
    }
}

private final class UpdateRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var lastRequest: URLRequest?

    func record(_ request: URLRequest) {
        lock.lock()
        lastRequest = request
        lock.unlock()
    }

    var recorded: URLRequest? {
        lock.lock()
        defer { lock.unlock() }
        return lastRequest
    }
}

private final class UpdateStubURLProtocol: URLProtocol, @unchecked Sendable {
    static let box = UpdateStubHandlerBox()

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = Self.box.currentHandler() else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let stub = handler(request)
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: stub.statusCode,
                  httpVersion: "HTTP/1.1",
                  headerFields: stub.headers
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct UpdateAssetSpec {
    let name: String
    let size: Int64
    let url: String
}

private func makeReleasePayload(
    tag: String = "v0.2.0",
    prerelease: Bool = false,
    draft: Bool = false,
    assets: [UpdateAssetSpec]? = nil
) -> Data {
    let defaultAssets = [
        UpdateAssetSpec(
            name: "PolyGate-0.2.0-macos-universal.zip",
            size: 12_345,
            url: "https://github.com/2373434278/PolyGate/releases/download/v0.2.0/PolyGate-0.2.0-macos-universal.zip"
        ),
        UpdateAssetSpec(
            name: "SHA256SUMS.txt",
            size: 128,
            url: "https://github.com/2373434278/PolyGate/releases/download/v0.2.0/SHA256SUMS.txt"
        )
    ]
    let payloadAssets = (assets ?? defaultAssets).map { asset in
        [
            "name": asset.name,
            "size": asset.size,
            "browser_download_url": asset.url
        ] as [String: Any]
    }
    let payload: [String: Any] = [
        "tag_name": tag,
        "prerelease": prerelease,
        "draft": draft,
        "assets": payloadAssets
    ]
    return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
}

final class GitHubReleaseClientTests: XCTestCase {
    private func makeClient(currentVersion: String = "0.1.0") -> GitHubReleaseClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UpdateStubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        return GitHubReleaseClient(
            session: session,
            currentVersion: AppVersion(currentVersion)
        )
    }

    private func assertThrows(
        _ matches: @escaping (AppUpdateError) -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> UpdateRelease
    ) async {
        do {
            _ = try await body()
            XCTFail("预期抛出 AppUpdateError", file: file, line: line)
        } catch let error as AppUpdateError {
            XCTAssertTrue(matches(error), "错误类型不符: \(error)", file: file, line: line)
        } catch {
            XCTFail("抛出非 AppUpdateError: \(error)", file: file, line: line)
        }
    }

    func testFetchLatestReleaseParsesAssetsAndSendsHeaders() async throws {
        defer { UpdateStubURLProtocol.box.reset() }
        let recorder = UpdateRequestRecorder()
        UpdateStubURLProtocol.box.install { request in
            recorder.record(request)
            return UpdateStubResponse(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                data: makeReleasePayload()
            )
        }
        let client = makeClient()

        let release = try await client.fetchLatestRelease()

        XCTAssertEqual(release.version, AppVersion("0.2.0"))
        XCTAssertEqual(release.assetSize, 12_345)
        XCTAssertEqual(
            release.assetURL.absoluteString,
            "https://github.com/2373434278/PolyGate/releases/download/v0.2.0/PolyGate-0.2.0-macos-universal.zip"
        )
        XCTAssertEqual(
            release.checksumURL.absoluteString,
            "https://github.com/2373434278/PolyGate/releases/download/v0.2.0/SHA256SUMS.txt"
        )
        let request = recorder.recorded
        XCTAssertEqual(
            request?.url?.absoluteString,
            "https://api.github.com/repos/2373434278/PolyGate/releases/latest"
        )
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "User-Agent"), "PolyGate/0.1.0")
    }

    func testFetchLatestReleaseRejectsMissingZipAsset() async {
        defer { UpdateStubURLProtocol.box.reset() }
        let checksumOnly = [
            UpdateAssetSpec(
                name: "SHA256SUMS.txt",
                size: 128,
                url: "https://github.com/2373434278/PolyGate/releases/download/v0.2.0/SHA256SUMS.txt"
            )
        ]
        UpdateStubURLProtocol.box.install { _ in
            UpdateStubResponse(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                data: makeReleasePayload(assets: checksumOnly)
            )
        }
        let client = makeClient()
        await assertThrows({ error in
            if case .missingAsset = error { return true }
            return false
        }, {
            try await client.fetchLatestRelease()
        })
    }

    func testFetchLatestReleaseRejectsNonGitHubAssetURL() async {
        defer { UpdateStubURLProtocol.box.reset() }
        let assets = [
            UpdateAssetSpec(
                name: "PolyGate-0.2.0-macos-universal.zip",
                size: 12_345,
                url: "https://example.com/PolyGate-0.2.0-macos-universal.zip"
            ),
            UpdateAssetSpec(
                name: "SHA256SUMS.txt",
                size: 128,
                url: "https://github.com/2373434278/PolyGate/releases/download/v0.2.0/SHA256SUMS.txt"
            )
        ]
        UpdateStubURLProtocol.box.install { _ in
            UpdateStubResponse(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                data: makeReleasePayload(assets: assets)
            )
        }
        let client = makeClient()
        await assertThrows({ error in
            if case .invalidRelease = error { return true }
            return false
        }, {
            try await client.fetchLatestRelease()
        })
    }

    func testFetchLatestReleaseRejectsInvalidTag() async {
        defer { UpdateStubURLProtocol.box.reset() }
        UpdateStubURLProtocol.box.install { _ in
            UpdateStubResponse(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                data: makeReleasePayload(tag: "v0.2")
            )
        }
        let client = makeClient()
        await assertThrows({ error in
            if case .invalidRelease = error { return true }
            return false
        }, {
            try await client.fetchLatestRelease()
        })
    }

    func testFetchChecksumRejectsOversizedBody() async {
        defer { UpdateStubURLProtocol.box.reset() }
        UpdateStubURLProtocol.box.install { _ in
            UpdateStubResponse(
                statusCode: 200,
                headers: ["Content-Type": "text/plain"],
                data: Data(repeating: 0x61, count: 64 * 1024 + 1)
            )
        }
        guard let version = AppVersion("0.2.0"),
              let assetURL = URL(string: "https://github.com/2373434278/PolyGate/releases/download/v0.2.0/PolyGate-0.2.0-macos-universal.zip"),
              let checksumURL = URL(string: "https://github.com/2373434278/PolyGate/releases/download/v0.2.0/SHA256SUMS.txt") else {
            XCTFail("无法构造测试发布信息")
            return
        }
        let release = UpdateRelease(
            version: version,
            assetURL: assetURL,
            checksumURL: checksumURL,
            assetSize: 12_345
        )
        let client = makeClient()
        do {
            _ = try await client.fetchChecksumData(for: release)
            XCTFail("预期抛出 invalidRelease")
        } catch let error as AppUpdateError {
            guard case .invalidRelease = error else {
                XCTFail("错误类型不符: \(error)")
                return
            }
        } catch {
            XCTFail("抛出非 AppUpdateError: \(error)")
        }
    }

    func testFetchLatestReleaseRejectsOversizedBody() async {
        defer { UpdateStubURLProtocol.box.reset() }
        UpdateStubURLProtocol.box.install { _ in
            UpdateStubResponse(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                data: Data(repeating: 0x61, count: 1024 * 1024)
            )
        }
        let client = makeClient()
        await assertThrows({ error in
            if case .invalidRelease = error { return true }
            return false
        }, {
            try await client.fetchLatestRelease()
        })
    }

    func testFetchLatestReleaseRejectsPrereleaseAndDraft() async {
        for (prerelease, draft) in [(true, false), (false, true)] {
            defer { UpdateStubURLProtocol.box.reset() }
            UpdateStubURLProtocol.box.install { _ in
                UpdateStubResponse(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    data: makeReleasePayload(prerelease: prerelease, draft: draft)
                )
            }
            let client = makeClient()
            await assertThrows({ error in
                if case .invalidRelease = error { return true }
                return false
            }, {
                try await client.fetchLatestRelease()
            })
        }
    }
}
