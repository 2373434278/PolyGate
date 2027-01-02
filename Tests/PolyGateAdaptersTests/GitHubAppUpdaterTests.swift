import Foundation
import XCTest
import PolyGateCore
import PolyGateDomain
@testable import PolyGateAdapters

/// 所有请求都返回 HTTP 500 的 URLProtocol 桩，用于触发 stage 失败清理路径。
private final class FailingUpdateURLProtocol: URLProtocol {
    static let requestCount = RequestCounter()

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requestCount.increment()
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: 500,
                  httpVersion: "HTTP/1.1",
                  headerFields: nil
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// 串行记录 URLProtocol 请求次数，供并发更新测试断言当前请求数。
private final class RequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }

    func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// GitHubAppUpdater 的位置分类与阶段清理测试。
final class GitHubAppUpdaterTests: XCTestCase {
    private let fm = FileManager.default

    /// 合法应用包位于可写目录时支持自动更新并解析当前版本。
    func testValidBundleInWritableDirectorySupportsUpdate() throws {
        let root = try makeTemporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let appURL = try makeAppBundle(in: root)
        let bundle = try XCTUnwrap(Bundle(url: appURL))
        let updater = GitHubAppUpdater(dataDirectory: root.appendingPathComponent("data"), bundle: bundle)
        XCTAssertEqual(updater.installSupport, .supported)
        XCTAssertEqual(updater.currentVersion, AppVersion("1.2.3"))
    }

    /// 标识不匹配或可执行文件不可执行时视为开发构建。
    func testInvalidBundleMetadataReportsDevelopmentBuild() throws {
        let root = try makeTemporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let wrongIDApp = try makeAppBundle(in: root.appendingPathComponent("wrong-id"), identifier: "com.example.other")
        let wrongIDBundle = try XCTUnwrap(Bundle(url: wrongIDApp))
        let wrongIDUpdater = GitHubAppUpdater(dataDirectory: root.appendingPathComponent("data1"), bundle: wrongIDBundle)
        XCTAssertEqual(wrongIDUpdater.installSupport, .developmentBuild)
        XCTAssertNil(wrongIDUpdater.currentVersion)

        let nonExecutableApp = try makeAppBundle(in: root.appendingPathComponent("non-exec"), executablePermissions: 0o644)
        let nonExecutableBundle = try XCTUnwrap(Bundle(url: nonExecutableApp))
        let nonExecutableUpdater = GitHubAppUpdater(dataDirectory: root.appendingPathComponent("data2"), bundle: nonExecutableBundle)
        XCTAssertEqual(nonExecutableUpdater.installSupport, .developmentBuild)
        XCTAssertNil(nonExecutableUpdater.currentVersion)
    }

    /// 应用包位于不可写父目录时报告只读位置。
    func testBundleInReadOnlyParentReportsReadOnlyLocation() throws {
        let root = try makeTemporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let appURL = try makeAppBundle(in: root)
        let bundle = try XCTUnwrap(Bundle(url: appURL))
        let resolvedParent = root.resolvingSymlinksInPath()
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: resolvedParent.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: resolvedParent.path) }
        let updater = GitHubAppUpdater(dataDirectory: root.appendingPathComponent("data"), bundle: bundle)
        XCTAssertEqual(updater.installSupport, .readOnlyLocation)
        XCTAssertEqual(updater.currentVersion, AppVersion("1.2.3"))
    }

    /// stage 下载失败后必须删除本次创建的版本暂存目录。
    func testStageFailureRemovesVersionDirectory() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let appURL = try makeAppBundle(in: root)
        let bundle = try XCTUnwrap(Bundle(url: appURL))
        let dataDirectory = root.appendingPathComponent("data")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FailingUpdateURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let updater = GitHubAppUpdater(dataDirectory: dataDirectory, bundle: bundle, session: session)
        let version = try XCTUnwrap(AppVersion("9.9.9"))
        let release = try makeRelease(version: version)

        do {
            _ = try await updater.stage(release)
            XCTFail("下载失败时 stage 不应成功")
        } catch {
            // 预期失败。
        }
        let workspace = UpdateWorkspace(dataDirectory: dataDirectory)
        XCTAssertFalse(fm.fileExists(atPath: workspace.versionDirectoryURL(for: version).path))
    }

    /// 同版本第二个等待者在等待槽位时被取消，不应启动第二组下载请求；首任务失败后槽位释放。
    func testCancelledStagingWaiterDoesNotStartSecondDownload() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let appURL = try makeAppBundle(in: root)
        let bundle = try XCTUnwrap(Bundle(url: appURL))
        let dataDirectory = root.appendingPathComponent("data")
        let beforeCount = FailingUpdateURLProtocol.requestCount.count()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FailingUpdateURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let updater = GitHubAppUpdater(dataDirectory: dataDirectory, bundle: bundle, session: session)
        let release = try makeRelease(version: try XCTUnwrap(AppVersion("9.9.8")))

        let first = Task { try await updater.stage(release) }
        let second = Task { try await updater.stage(release) }
        second.cancel()

        do {
            _ = try await first.value
            XCTFail("下载失败时首个 stage 不应成功")
        } catch {
            // 预期失败。
        }
        do {
            _ = try await second.value
            XCTFail("等待期间取消的 stage 不应成功")
        } catch is CancellationError {
            // 预期取消。
        } catch {
            XCTFail("取消应抛出 CancellationError: \(error)")
        }
        XCTAssertEqual(FailingUpdateURLProtocol.requestCount.count() - beforeCount, 1)
        let workspace = UpdateWorkspace(dataDirectory: dataDirectory)
        XCTAssertFalse(fm.fileExists(atPath: workspace.versionDirectoryURL(for: release.version).path))
    }

    /// 安装必须拒绝版本不高于当前版本、路径不在该版本暂存目录或暂存应用缺失的情况。
    func testInstallRejectsInvalidVersionPathAndMissingStagedApplication() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let appURL = try makeAppBundle(in: root)
        let bundle = try XCTUnwrap(Bundle(url: appURL))
        let dataDirectory = root.appendingPathComponent("data")
        let updater = GitHubAppUpdater(dataDirectory: dataDirectory, bundle: bundle)
        let workspace = UpdateWorkspace(dataDirectory: dataDirectory)
        let current = try XCTUnwrap(AppVersion("1.2.3"))

        do {
            _ = try await updater.install(
                StagedUpdate(version: try XCTUnwrap(AppVersion("1.2.3")), applicationURL: workspace.extractedAppURL(for: current)),
                currentProcessID: 1
            )
            XCTFail("不变更版本应拒绝安装")
        } catch let error as AppUpdateError {
            guard case .invalidPackage = error else {
                XCTFail("错误类型不符: \(error)")
                return
            }
        }

        do {
            _ = try await updater.install(
                StagedUpdate(version: try XCTUnwrap(AppVersion("1.2.4")), applicationURL: appURL),
                currentProcessID: 1
            )
            XCTFail("路径不在版本暂存目录应拒绝安装")
        } catch let error as AppUpdateError {
            guard case .invalidPackage = error else {
                XCTFail("错误类型不符: \(error)")
                return
            }
        }

        let missingVersion = try XCTUnwrap(AppVersion("1.2.5"))
        do {
            _ = try await updater.install(
                StagedUpdate(version: missingVersion, applicationURL: workspace.extractedAppURL(for: missingVersion)),
                currentProcessID: 1
            )
            XCTFail("暂存应用缺失应拒绝安装")
        } catch let error as AppUpdateError {
            guard case .io = error else {
                XCTFail("错误类型不符: \(error)")
                return
            }
        }
    }

    /// 构造测试发布描述。
    private func makeRelease(version: AppVersion) throws -> UpdateRelease {
        UpdateRelease(
            version: version,
            assetURL: try XCTUnwrap(URL(string: "https://github.com/example/polygate/releases/download/v\(version)/PolyGate-\(version)-macos-universal.zip")),
            checksumURL: try XCTUnwrap(URL(string: "https://github.com/example/polygate/releases/download/v\(version)/SHA256SUMS.txt")),
            assetSize: 100
        )
    }

    /// 创建独立临时目录。
    private func makeTemporaryDirectory() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("GitHubAppUpdaterTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        return url
    }

    /// 创建可被 Bundle 解析的最小 `.app` 结构。
    private func makeAppBundle(
        in parent: URL,
        identifier: String = PolyGateAppIdentity.bundleIdentifier,
        executablePermissions: Int = 0o755
    ) throws -> URL {
        let appURL = parent.appendingPathComponent("PolyGate.app", isDirectory: true)
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": identifier,
            "CFBundleShortVersionString": "1.2.3",
            "CFBundleExecutable": "PolyGate",
            "CFBundlePackageType": "APPL"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))
        let executableURL = macOS.appendingPathComponent("PolyGate")
        try Data().write(to: executableURL)
        try fm.setAttributes([.posixPermissions: executablePermissions], ofItemAtPath: executableURL.path)
        return appURL
    }
}
