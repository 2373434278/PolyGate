import CryptoKit
import XCTest
import PolyGateAdapters
import PolyGateCore
import PolyGateDomain

private actor RecordingBunDownloader: BunAssetDownloading {
    let data: Data
    private(set) var requestedURLs: [URL] = []

    init(data: Data) {
        self.data = data
    }

    func download(
        _ url: URL,
        to destination: URL,
        maxBytes: Int64,
        timeout: TimeInterval
    ) async throws {
        requestedURLs.append(url)
        try data.write(to: destination)
    }
}

private actor ScriptedRuntimeCommandRunner: RuntimeCommandRunning {
    enum Mode: Sendable {
        case success
        case dittoFailure
        case wrongArchitecture
        case wrongVersion
        case noisyVersion
    }

    let mode: Mode
    private(set) var requests: [RuntimeCommandRequest] = []

    init(mode: Mode) {
        self.mode = mode
    }

    func run(_ request: RuntimeCommandRequest, timeout: Duration) async throws -> RuntimeCommandResult {
        requests.append(request)
        let executableName = request.executableURL.lastPathComponent
        if executableName == "ditto" {
            if mode == .dittoFailure {
                return RuntimeCommandResult(status: 1, output: "corrupt archive")
            }
            let extractionRoot = URL(fileURLWithPath: request.arguments[3], isDirectory: true)
            let binaryDirectory = extractionRoot
                .appendingPathComponent("bun-darwin-aarch64", isDirectory: true)
            try FileManager.default.createDirectory(at: binaryDirectory, withIntermediateDirectories: true)
            try Data("fake-bun-binary".utf8).write(
                to: binaryDirectory.appendingPathComponent("bun", isDirectory: false)
            )
            return RuntimeCommandResult(status: 0, output: "")
        }
        if executableName == "lipo" {
            let output = mode == .wrongArchitecture ? "x86_64\n" : "arm64\n"
            return RuntimeCommandResult(status: 0, output: output)
        }
        if request.arguments.count == 2, request.arguments.first == "-e" {
            let output: String
            switch mode {
            case .wrongVersion:
                output = "1.4.9\n"
            case .noisyVersion:
                output = "warning: experimental feature\n1.5.0\n"
            default:
                output = "1.5.0\n"
            }
            return RuntimeCommandResult(status: 0, output: output)
        }
        return RuntimeCommandResult(status: 1, output: "unexpected command: \(executableName)")
    }
}

final class BunRuntimeInstallerTests: XCTestCase {
    private var root: URL!
    private var staging: URL!
    private let archiveData = Data("fake-bun-archive-bytes".utf8)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-runtime-installer-\(UUID().uuidString)", isDirectory: true)
        staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(
            at: staging,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makePlan(
        sha256: String? = nil,
        byteSize: Int64? = nil,
        url: URL = BunRuntimePlan.current.arm64.url
    ) -> BunRuntimePlan {
        let asset = BunRuntimeAsset(
            url: url,
            sha256: sha256 ?? sha256Hex(of: archiveData),
            byteSize: byteSize ?? Int64(archiveData.count)
        )
        return BunRuntimePlan(version: "1.5.0", arm64: asset, x64: asset)
    }

    private func makeInstaller(
        downloader: any BunAssetDownloading,
        runner: ScriptedRuntimeCommandRunner,
        availableCapacity: @escaping @Sendable (URL) -> Int64? = { _ in nil },
        resumeCacheDirectory: URL? = nil
    ) -> BunRuntimeInstaller {
        BunRuntimeInstaller(
            downloader: downloader,
            commandRunner: runner,
            availableCapacity: availableCapacity,
            downloadTimeout: 1,
            extractionTimeout: .seconds(5),
            verificationTimeout: .seconds(5),
            selfTestTimeout: .seconds(5),
            resumeCacheDirectory: resumeCacheDirectory
        )
    }

    private actor StageRecorder {
        private(set) var stages: [BunRuntimeInstallStage] = []
        func record(_ stage: BunRuntimeInstallStage) {
            stages.append(stage)
        }
    }

    private func installWithRecorder(
        installer: BunRuntimeInstaller,
        plan: BunRuntimePlan,
        architecture: BunRuntimeArchitecture = .arm64
    ) async throws -> (VerifiedBunRuntime, [BunRuntimeInstallStage]) {
        let recorder = StageRecorder()
        let result = try await installer.install(
            plan: plan,
            architecture: architecture,
            stagingDirectory: staging,
            onStage: { stage in await recorder.record(stage) }
        )
        let stages = await recorder.stages
        return (result, stages)
    }

    func testInstallRuntimeVerifiesExtractsAndSelfTests() async throws {
        let downloader = RecordingBunDownloader(data: archiveData)
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let installer = makeInstaller(downloader: downloader, runner: runner)

        let (verified, stages) = try await installWithRecorder(
            installer: installer,
            plan: makePlan()
        )

        XCTAssertEqual(verified.version, "1.5.0")
        XCTAssertEqual(verified.binaryURL, staging.appendingPathComponent("bun", isDirectory: false))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: verified.binaryURL.path))
        let attributes = try FileManager.default.attributesOfItem(atPath: verified.binaryURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual(
            stages,
            [.downloading, .verifyingChecksum, .extracting, .verifyingArchitecture, .selfTesting]
        )
        let urls = await downloader.requestedURLs
        XCTAssertEqual(urls, [makePlan().arm64.url])
        let requests = await runner.requests
        XCTAssertEqual(requests.map { $0.executableURL.path }, [
            "/usr/bin/ditto",
            "/usr/bin/lipo",
            verified.binaryURL.path,
        ])
        XCTAssertFalse(requests.contains { $0.executableURL.path == "/bin/sh" })
        XCTAssertEqual(requests[0].arguments.prefix(2).map { $0 }, ["-x", "-k"])
        XCTAssertEqual(requests[1].arguments, ["-archs", verified.binaryURL.path])
        XCTAssertEqual(requests[2].arguments.count, 2)
        XCTAssertEqual(requests[2].arguments.first, "-e")
        XCTAssertTrue(requests[2].arguments[1].contains("AsyncLocalStorage"))
        XCTAssertTrue(requests[2].arguments[1].contains("fetch"))
        XCTAssertTrue(requests[2].arguments[1].contains("node:fs"))
    }

    func testChecksumMismatchFailsClosedWithoutRunningCommands() async throws {
        let downloader = RecordingBunDownloader(data: archiveData)
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let installer = makeInstaller(downloader: downloader, runner: runner)
        let plan = makePlan(sha256: String(repeating: "0", count: 64))

        do {
            _ = try await installWithRecorder(installer: installer, plan: plan)
            XCTFail("摘要不符应失败")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .checksumMismatch)
            XCTAssertEqual(error.code.rawValue, "RUNTIME_CHECKSUM_MISMATCH")
        }
        let requests = await runner.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.appendingPathComponent("bun").path))
    }

    func testByteSizeMismatchFailsClosedWithChecksumError() async throws {
        let downloader = RecordingBunDownloader(data: archiveData)
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let installer = makeInstaller(downloader: downloader, runner: runner)
        let plan = makePlan(byteSize: Int64(archiveData.count + 10))

        do {
            _ = try await installWithRecorder(installer: installer, plan: plan)
            XCTFail("字节数不符应失败")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .checksumMismatch)
        }
        let requests = await runner.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testArchiveExtractionFailureMapsToArchiveInvalid() async throws {
        let downloader = RecordingBunDownloader(data: archiveData)
        let runner = ScriptedRuntimeCommandRunner(mode: .dittoFailure)
        let installer = makeInstaller(downloader: downloader, runner: runner)

        do {
            _ = try await installWithRecorder(installer: installer, plan: makePlan())
            XCTFail("解压失败应失败")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .archiveInvalid)
            XCTAssertEqual(error.outputTail, "corrupt archive")
        }
    }

    func testArchitectureMismatchFailsClosedBeforeSelfTest() async throws {
        let downloader = RecordingBunDownloader(data: archiveData)
        let runner = ScriptedRuntimeCommandRunner(mode: .wrongArchitecture)
        let installer = makeInstaller(downloader: downloader, runner: runner)

        do {
            _ = try await installWithRecorder(installer: installer, plan: makePlan())
            XCTFail("架构不符应失败")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .archMismatch)
        }
        let requests = await runner.requests
        XCTAssertEqual(requests.count, 2)
    }

    func testSelfTestAcceptsVersionOnLaterOutputLine() async throws {
        let downloader = RecordingBunDownloader(data: archiveData)
        let runner = ScriptedRuntimeCommandRunner(mode: .noisyVersion)
        let installer = makeInstaller(downloader: downloader, runner: runner)

        let (verified, _) = try await installWithRecorder(
            installer: installer,
            plan: makePlan()
        )

        XCTAssertEqual(verified.version, "1.5.0")
    }

    func testSelfTestVersionMismatchFailsClosed() async throws {
        let downloader = RecordingBunDownloader(data: archiveData)
        let runner = ScriptedRuntimeCommandRunner(mode: .wrongVersion)
        let installer = makeInstaller(downloader: downloader, runner: runner)

        do {
            _ = try await installWithRecorder(installer: installer, plan: makePlan())
            XCTFail("版本不符应失败")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .selfTestFailed)
            XCTAssertEqual(error.outputTail, "1.4.9\n")
        }
    }

    func testUntrustedAssetURLIsRejectedBeforeDownload() async throws {
        let downloader = RecordingBunDownloader(data: archiveData)
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let installer = makeInstaller(downloader: downloader, runner: runner)
        let untrustedURL = URL(string: "http://example.com/bun.zip")
            ?? URL(fileURLWithPath: "/untrusted/bun.zip")
        let plan = makePlan(url: untrustedURL)

        do {
            _ = try await installWithRecorder(installer: installer, plan: plan)
            XCTFail("非信任域地址应失败")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .downloadFailed)
        }
        let requested = await downloader.requestedURLs
        XCTAssertTrue(requested.isEmpty)
    }

    func testRealBunRuntimeInstallWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["POLYGATE_RUN_REAL_BUN_RUNTIME_TESTS"] == "1" else {
            throw XCTSkip("真实 Bun 运行时下载测试需要 POLYGATE_RUN_REAL_BUN_RUNTIME_TESTS=1")
        }
        let installer = BunRuntimeInstaller(
            downloader: URLSessionBunAssetDownloader(),
            commandRunner: ProcessRuntimeCommandRunner()
        )
        let (verified, stages) = try await installWithRecorder(
            installer: installer,
            plan: .current,
            architecture: .arm64
        )
        XCTAssertEqual(verified.version, "1.5.0")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: verified.binaryURL.path))
        XCTAssertTrue(stages.contains(.downloading))
        XCTAssertTrue(stages.contains(.verifyingChecksum))
        XCTAssertTrue(stages.contains(.extracting))
        XCTAssertTrue(stages.contains(.verifyingArchitecture))
        XCTAssertTrue(stages.contains(.selfTesting))
    }

    func testInsufficientDiskSpaceIsRejectedBeforeDownload() async throws {
        let downloader = RecordingBunDownloader(data: archiveData)
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let installer = makeInstaller(
            downloader: downloader,
            runner: runner,
            availableCapacity: { _ in 1 }
        )

        do {
            _ = try await installWithRecorder(installer: installer, plan: makePlan())
            XCTFail("空间不足应失败")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .installFailed)
        }
        let requested = await downloader.requestedURLs
        XCTAssertTrue(requested.isEmpty)
    }

    /// 续传缓存目录无法创建时只能退化为单次安装内重试，不得阻断安装。
    func testInstallDegradesWhenResumeCacheDirectoryCannotBeCreated() async throws {
        let prefix = Data(archiveData.prefix(8))
        let suffix = archiveData.dropFirst(8)
        let downloader = ScriptedBunDownloader(outcomes: [
            .partialAndFail(prefix),
            .appendAndSucceed(Data(suffix)),
        ])
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let blockingPath = root.appendingPathComponent("blocking-file", isDirectory: false)
        try Data("x".utf8).write(to: blockingPath)
        let unusableCache = blockingPath.appendingPathComponent("resume-cache", isDirectory: true)
        let installer = makeInstaller(
            downloader: downloader,
            runner: runner,
            resumeCacheDirectory: unusableCache
        )

        let (verified, _) = try await installWithRecorder(installer: installer, plan: makePlan())

        XCTAssertEqual(verified.version, "1.5.0")
        let attempts = await downloader.attempts
        XCTAssertEqual(attempts, 2)
    }

    func testInstallResumesPartialDownloadFromResumeCache() async throws {
        let prefix = archiveData.prefix(8)
        let suffix = archiveData.dropFirst(8)
        let downloader = ScriptedBunDownloader(outcomes: [
            .partialAndFail(Data(prefix)),
            .appendAndSucceed(Data(suffix)),
        ])
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let resumeCache = root.appendingPathComponent("resume-cache", isDirectory: true)
        let installer = makeInstaller(
            downloader: downloader,
            runner: runner,
            resumeCacheDirectory: resumeCache
        )
        let plan = makePlan()

        let (verified, _) = try await installWithRecorder(installer: installer, plan: plan)

        XCTAssertEqual(verified.version, "1.5.0")
        let attempts = await downloader.attempts
        XCTAssertEqual(attempts, 2)
        let startingSizes = await downloader.startingSizes
        XCTAssertEqual(startingSizes, [0, Int64(prefix.count)])
        let cacheFile = resumeCache.appendingPathComponent(
            "\(plan.arm64.sha256).partial",
            isDirectory: false
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFile.path))
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: resumeCache.path)
        let permissions = try XCTUnwrap(directoryAttributes[.posixPermissions] as? NSNumber).intValue
        XCTAssertEqual(permissions & 0o777, 0o700)
    }

    /// 取消与瞬时下载错误竞态时必须抛出 CancellationError 并保留已下载部分，而不是报告下载失败。
    func testInstallCancellationDuringTransientFailureThrowsCancellationError() async throws {
        let prefix = Data(archiveData.prefix(8))
        let downloader = ScriptedBunDownloader(outcomes: [
            .cancelAndFail(prefix, .io("connection dropped")),
            .appendAndSucceed(archiveData),
        ])
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let resumeCache = root.appendingPathComponent("resume-cache", isDirectory: true)
        let installer = makeInstaller(
            downloader: downloader,
            runner: runner,
            resumeCacheDirectory: resumeCache
        )
        let plan = makePlan()

        do {
            _ = try await installWithRecorder(installer: installer, plan: plan)
            XCTFail("取消应抛出 CancellationError")
        } catch is CancellationError {
            // 预期取消传播。
        }
        let attempts = await downloader.attempts
        XCTAssertEqual(attempts, 1)
        let cacheFile = resumeCache.appendingPathComponent(
            "\(plan.arm64.sha256).partial",
            isDirectory: false
        )
        XCTAssertEqual(try Data(contentsOf: cacheFile), prefix)
    }

    func testInstallRetriesTransientDownloadFailureWithoutPartialBytes() async throws {
        let downloader = ScriptedBunDownloader(outcomes: [
            .fail(.io("connection dropped")),
            .appendAndSucceed(archiveData),
        ])
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let resumeCache = root.appendingPathComponent("resume-cache", isDirectory: true)
        let installer = makeInstaller(
            downloader: downloader,
            runner: runner,
            resumeCacheDirectory: resumeCache
        )
        let plan = makePlan()

        let (verified, _) = try await installWithRecorder(installer: installer, plan: plan)

        XCTAssertEqual(verified.version, "1.5.0")
        let attempts = await downloader.attempts
        XCTAssertEqual(attempts, 2)
        let startingSizes = await downloader.startingSizes
        XCTAssertEqual(startingSizes, [0, 0])
        let cacheFile = resumeCache.appendingPathComponent(
            "\(plan.arm64.sha256).partial",
            isDirectory: false
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFile.path))
    }

    func testInstallDoesNotRetryNonTransientIOFailure() async throws {
        let downloader = ScriptedBunDownloader(outcomes: [
            .fail(.io("operation not permitted")),
            .appendAndSucceed(archiveData),
        ])
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let installer = makeInstaller(downloader: downloader, runner: runner)
        let plan = makePlan()

        do {
            _ = try await installWithRecorder(installer: installer, plan: plan)
            XCTFail("本地权限失败不应重试")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .downloadFailed)
            XCTAssertEqual(error.diagnostic, .permissionDenied)
        }
        let attempts = await downloader.attempts
        XCTAssertEqual(attempts, 1)
    }

    func testInstallRetriesTLSNetworkFailure() async throws {
        let downloader = ScriptedBunDownloader(outcomes: [
            .fail(.network(URLError.secureConnectionFailed.rawValue, "TLS 握手失败")),
            .appendAndSucceed(archiveData),
        ])
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let installer = makeInstaller(downloader: downloader, runner: runner)

        let (verified, _) = try await installWithRecorder(
            installer: installer,
            plan: makePlan()
        )

        XCTAssertEqual(verified.version, "1.5.0")
        let attempts = await downloader.attempts
        XCTAssertEqual(attempts, 2)
    }

    func testInstallRetriesServerFailureWithoutPartialBytes() async throws {
        let downloader = ScriptedBunDownloader(outcomes: [
            .fail(.httpStatus(503, retryAfter: nil)),
            .appendAndSucceed(archiveData),
        ])
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let installer = makeInstaller(downloader: downloader, runner: runner)

        let (verified, _) = try await installWithRecorder(
            installer: installer,
            plan: makePlan()
        )

        XCTAssertEqual(verified.version, "1.5.0")
        let attempts = await downloader.attempts
        XCTAssertEqual(attempts, 2)
    }

    func testInstallDoesNotRetryUntrustedDownloadFailure() async throws {
        let downloader = ScriptedBunDownloader(outcomes: [
            .fail(.untrustedURL),
            .appendAndSucceed(archiveData),
        ])
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let installer = makeInstaller(downloader: downloader, runner: runner)

        do {
            _ = try await installWithRecorder(installer: installer, plan: makePlan())
            XCTFail("不受信任下载应失败且不重试")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .downloadFailed)
            XCTAssertEqual(error.diagnostic, .untrustedSource)
        }
        let attempts = await downloader.attempts
        XCTAssertEqual(attempts, 1)
    }

    func testInstallDoesNotRetryUntrustedFailureWhenPartialCacheExists() async throws {
        let prefix = Data(archiveData.prefix(8))
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let resumeCache = root.appendingPathComponent("resume-cache", isDirectory: true)
        let plan = makePlan()
        try FileManager.default.createDirectory(at: resumeCache, withIntermediateDirectories: true)
        try prefix.write(
            to: resumeCache.appendingPathComponent("\(plan.arm64.sha256).partial")
        )
        let downloader = ScriptedBunDownloader(outcomes: [
            .fail(.untrustedURL),
            .appendAndSucceed(archiveData),
        ])
        let installer = makeInstaller(
            downloader: downloader,
            runner: runner,
            resumeCacheDirectory: resumeCache
        )

        do {
            _ = try await installWithRecorder(installer: installer, plan: plan)
            XCTFail("不受信任来源即使有部分缓存也不应重试")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .downloadFailed)
            XCTAssertEqual(error.diagnostic, .untrustedSource)
        }
        let attempts = await downloader.attempts
        XCTAssertEqual(attempts, 1)
    }

    func testInstallClearsResumeCacheWhenDownloadExceedsSizeLimit() async throws {
        let prefix = Data(archiveData.prefix(8))
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let resumeCache = root.appendingPathComponent("resume-cache", isDirectory: true)
        let plan = makePlan()
        try FileManager.default.createDirectory(at: resumeCache, withIntermediateDirectories: true)
        let cacheFile = resumeCache.appendingPathComponent("\(plan.arm64.sha256).partial")
        try prefix.write(to: cacheFile)
        let downloader = ScriptedBunDownloader(outcomes: [
            .appendAndSucceed(archiveData + Data("overflow".utf8)),
        ])
        let installer = makeInstaller(
            downloader: downloader,
            runner: runner,
            resumeCacheDirectory: resumeCache
        )
        let oversizedPlan = makePlan(byteSize: Int64(archiveData.count))

        do {
            _ = try await installWithRecorder(installer: installer, plan: oversizedPlan)
            XCTFail("超出字节上限应失败")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .downloadFailed)
            XCTAssertEqual(error.diagnostic, .sizeLimitExceeded)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFile.path))
        let attempts = await downloader.attempts
        XCTAssertEqual(attempts, 1)
    }

    func testInstallPersistsPartialToResumeCacheWhenRetriesExhausted() async throws {
        let prefix = Data(archiveData.prefix(8))
        let downloader = ScriptedBunDownloader(outcomes: [
            .partialAndFail(prefix),
            .partialAndFail(prefix),
        ])
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let resumeCache = root.appendingPathComponent("resume-cache", isDirectory: true)
        let installer = makeInstaller(
            downloader: downloader,
            runner: runner,
            resumeCacheDirectory: resumeCache
        )
        let plan = makePlan()

        do {
            _ = try await installWithRecorder(installer: installer, plan: plan)
            XCTFail("重试耗尽应失败")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .downloadFailed)
        }
        let attempts = await downloader.attempts
        XCTAssertEqual(attempts, 2)
        let cacheFile = resumeCache.appendingPathComponent(
            "\(plan.arm64.sha256).partial",
            isDirectory: false
        )
        XCTAssertEqual(try Data(contentsOf: cacheFile), prefix)
        let attributes = try FileManager.default.attributesOfItem(atPath: cacheFile.path)
        let permissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
        XCTAssertEqual(permissions & 0o777, 0o600)
    }

    func testSymlinkResumeCacheDirectoryIsRejectedBeforeDownload() async throws {
        let downloader = RecordingBunDownloader(data: archiveData)
        let runner = ScriptedRuntimeCommandRunner(mode: .success)
        let outside = root.appendingPathComponent("outside-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let resumeCache = root.appendingPathComponent("resume-cache", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: resumeCache, withDestinationURL: outside)
        let installer = makeInstaller(
            downloader: downloader,
            runner: runner,
            resumeCacheDirectory: resumeCache
        )

        do {
            _ = try await installWithRecorder(installer: installer, plan: makePlan())
            XCTFail("符号链接续传目录应被拒绝")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .installFailed)
        }
        let requested = await downloader.requestedURLs
        XCTAssertTrue(requested.isEmpty)
    }
}

private actor ScriptedBunDownloader: BunAssetDownloading {
    enum Outcome: Sendable {
        case partialAndFail(Data)
        case cancelAndFail(Data, BunAssetDownloadError)
        case appendAndSucceed(Data)
        case fail(BunAssetDownloadError)
    }

    private let outcomes: [Outcome]
    private(set) var attempts = 0
    private(set) var startingSizes: [Int64] = []

    init(outcomes: [Outcome]) {
        self.outcomes = outcomes
    }

    func download(
        _ url: URL,
        to destination: URL,
        maxBytes: Int64,
        timeout: TimeInterval
    ) async throws {
        attempts += 1
        let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path)
        let existing = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        startingSizes.append(existing)
        let outcome = outcomes[min(attempts - 1, outcomes.count - 1)]
        switch outcome {
        case .partialAndFail(let data):
            try data.write(to: destination)
            throw BunAssetDownloadError.io("connection dropped")
        case .cancelAndFail(let data, let error):
            withUnsafeCurrentTask { $0?.cancel() }
            try data.write(to: destination)
            throw error
        case .appendAndSucceed(let data):
            if !FileManager.default.fileExists(atPath: destination.path) {
                try Data().write(to: destination)
            }
            let handle = try FileHandle(forWritingTo: destination)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            try handle.synchronize()
        case .fail(let error):
            throw error
        }
    }
}
