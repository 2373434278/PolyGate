import Foundation
import XCTest
import PolyGateAdapters
import PolyGateDomain

/// `URLSessionBunAssetDownloader` 的 Range 续传与回退行为测试。
final class BunAssetDownloaderTests: XCTestCase {
    private var root: URL!
    private var destination: URL!
    private let url = BunRuntimePlan.current.arm64.url

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-asset-downloader-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        destination = root.appendingPathComponent("download.zip", isDirectory: false)
        DownloadProtocolStub.handler = nil
        DownloadProtocolStub.requests = []
        DownloadProtocolStub.responseURL = nil
    }

    override func tearDownWithError() throws {
        DownloadProtocolStub.handler = nil
        DownloadProtocolStub.requests = []
        DownloadProtocolStub.responseURL = nil
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DownloadProtocolStub.self]
        return URLSession(configuration: configuration)
    }

    /// 已有部分文件时应发送 Range，并在 206 响应后追加剩余字节。
    func testDownloadResumesFromPartialFileWithRangeRequest() async throws {
        let full = Data("0123456789".utf8)
        let prefix = full.prefix(4)
        let suffix = full.dropFirst(4)
        try Data(prefix).write(to: destination)
        DownloadProtocolStub.handler = { request in
            let status = request.value(forHTTPHeaderField: "Range") == "bytes=4-" ? 206 : 500
            let headers = status == 206
                ? ["Content-Range": "bytes 4-9/10", "Content-Length": "6"]
                : [:]
            return (status, headers, Data(suffix))
        }
        let downloader = URLSessionBunAssetDownloader(session: makeSession())

        try await downloader.download(url, to: destination, maxBytes: 10, timeout: 5)

        XCTAssertEqual(try Data(contentsOf: destination), full)
        XCTAssertEqual(DownloadProtocolStub.requests.first?.value(forHTTPHeaderField: "Range"), "bytes=4-")
    }

    /// 服务器忽略 Range 返回 200 时应丢弃旧字节并从头写入。
    func testDownloadOverwritesWhenServerIgnoresRange() async throws {
        let full = Data("complete-archive".utf8)
        try Data("stale".utf8).write(to: destination)
        DownloadProtocolStub.handler = { _ in
            (200, ["Content-Length": "\(full.count)"], full)
        }
        let downloader = URLSessionBunAssetDownloader(session: makeSession())

        try await downloader.download(url, to: destination, maxBytes: Int64(full.count), timeout: 5)

        XCTAssertEqual(try Data(contentsOf: destination), full)
        XCTAssertEqual(DownloadProtocolStub.requests.first?.value(forHTTPHeaderField: "Range"), "bytes=5-")
    }

    /// 206 响应起始偏移与本地文件不符时应丢弃旧字节并回退一次无 Range 请求。
    func testDownloadFallsBackToFreshRequestWhenContentRangeStartMismatches() async throws {
        let full = Data("0123456789".utf8)
        try Data("0123".utf8).write(to: destination)
        DownloadProtocolStub.handler = { request in
            if request.value(forHTTPHeaderField: "Range") != nil {
                return (206, ["Content-Range": "bytes 0-5/6"], Data("abcdef".utf8))
            }
            return (200, ["Content-Length": "\(full.count)"], full)
        }
        let downloader = URLSessionBunAssetDownloader(session: makeSession())

        try await downloader.download(url, to: destination, maxBytes: 10, timeout: 5)

        XCTAssertEqual(try Data(contentsOf: destination), full)
        XCTAssertEqual(DownloadProtocolStub.requests.count, 2)
        XCTAssertEqual(DownloadProtocolStub.requests.first?.value(forHTTPHeaderField: "Range"), "bytes=4-")
        XCTAssertNil(DownloadProtocolStub.requests.last?.value(forHTTPHeaderField: "Range"))
    }

    /// 416 响应应丢弃失效续传文件并回退一次无 Range 请求。
    func testDownloadFallsBackToFreshRequestWhenRangeNotSatisfiable() async throws {
        let full = Data("complete-archive".utf8)
        try Data("stale".utf8).write(to: destination)
        DownloadProtocolStub.handler = { request in
            if request.value(forHTTPHeaderField: "Range") != nil {
                return (416, [:], Data())
            }
            return (200, ["Content-Length": "\(full.count)"], full)
        }
        let downloader = URLSessionBunAssetDownloader(session: makeSession())

        try await downloader.download(url, to: destination, maxBytes: Int64(full.count), timeout: 5)

        XCTAssertEqual(try Data(contentsOf: destination), full)
        XCTAssertEqual(DownloadProtocolStub.requests.count, 2)
    }

    /// 已满尺寸的旧文件可能是下载失败残留，必须丢弃并重新请求而不是直接当成功。
    func testDownloadRedownloadsWhenExistingFileIsAlreadyAtMaxSize() async throws {
        let full = Data("0123456789".utf8)
        try full.write(to: destination)
        DownloadProtocolStub.handler = { _ in
            (200, ["Content-Length": "\(full.count)"], full)
        }
        let downloader = URLSessionBunAssetDownloader(session: makeSession())

        try await downloader.download(
            url,
            to: destination,
            maxBytes: Int64(full.count),
            timeout: 5
        )

        XCTAssertEqual(DownloadProtocolStub.requests.count, 1)
        XCTAssertEqual(try Data(contentsOf: destination), full)
    }

    /// 恶意超大 Content-Length 不得触发整数溢出。
    func testDownloadRejectsHugeExpectedContentLengthWithoutOverflow() async throws {
        try Data("0123".utf8).write(to: destination)
        DownloadProtocolStub.handler = { _ in
            (206, ["Content-Range": "bytes 4-9/10", "Content-Length": "9223372036854775807"], Data())
        }
        let downloader = URLSessionBunAssetDownloader(session: makeSession())

        do {
            try await downloader.download(url, to: destination, maxBytes: 10, timeout: 5)
            XCTFail("超大 Content-Length 应失败")
        } catch let error as BunAssetDownloadError {
            guard case .tooLarge = error else {
                return XCTFail("意外错误：\(error)")
            }
        }
    }

    /// GitHub 302 重定向到官方 CDN 主机应被接受。
    func testDownloadAcceptsGitHubCDNRedirect() async throws {
        let full = Data("complete-archive".utf8)
        DownloadProtocolStub.responseURL = URL(
            string: "https://objects.githubusercontent.com/github-production-release-asset/123"
        )
        DownloadProtocolStub.handler = { _ in
            (200, ["Content-Length": "\(full.count)"], full)
        }
        let downloader = URLSessionBunAssetDownloader(session: makeSession())

        try await downloader.download(url, to: destination, maxBytes: Int64(full.count), timeout: 5)

        XCTAssertEqual(try Data(contentsOf: destination), full)
    }

    /// URLSession 传输错误必须保留原始 URLError 错误码，供重试与诊断分类使用。
    func testDownloadPreservesURLErrorCodeWhenTransportFails() async throws {
        DownloadProtocolStub.handler = nil
        let downloader = URLSessionBunAssetDownloader(session: makeSession())

        do {
            try await downloader.download(url, to: destination, maxBytes: 100, timeout: 5)
            XCTFail("传输失败应抛出错误")
        } catch let error as BunAssetDownloadError {
            guard case let .network(code, _) = error else {
                return XCTFail("预期保留网络错误码，实际 \(error)")
            }
            XCTAssertEqual(code, URLError.badServerResponse.rawValue)
        }
    }

    /// 重定向到非 GitHub 信任域时必须失败关闭。
    func testDownloadRejectsUntrustedRedirectHost() async throws {
        let full = Data("complete-archive".utf8)
        DownloadProtocolStub.responseURL = URL(string: "https://evil.example/archive.zip")
        DownloadProtocolStub.handler = { _ in
            (200, ["Content-Length": "\(full.count)"], full)
        }
        let downloader = URLSessionBunAssetDownloader(session: makeSession())

        do {
            try await downloader.download(url, to: destination, maxBytes: Int64(full.count), timeout: 5)
            XCTFail("不受信任的重定向应失败")
        } catch let error as BunAssetDownloadError {
            guard case .untrustedURL = error else {
                return XCTFail("意外错误：\(error)")
            }
        }
    }
}

private final class DownloadProtocolStub: URLProtocol, @unchecked Sendable {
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
