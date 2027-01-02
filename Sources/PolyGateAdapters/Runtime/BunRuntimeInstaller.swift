import Foundation
import PolyGateCore
import PolyGateDomain

/// 运行时资产下载错误。
public enum BunAssetDownloadError: Error, Sendable, Equatable, LocalizedError {
    /// 下载地址不在 `https://github.com` 信任域。
    case untrustedURL
    /// HTTP 响应非 2xx；携带 `Retry-After` 解析出的重试等待秒数（若有）。
    case httpStatus(Int, retryAfter: TimeInterval?)
    /// 响应或落盘大小超过上限。
    case tooLarge
    /// 保留原始 `URLError.Code` 的网络传输失败（code + 本地化描述）。
    case network(Int, String)
    /// 其他网络/IO 失败。
    case io(String)

    /// 错误描述。
    public var errorDescription: String? {
        switch self {
        case .untrustedURL: return "下载地址不受信任"
        case let .httpStatus(code, _): return "HTTP 响应状态码 \(code)"
        case .tooLarge: return "下载内容超出大小上限"
        case let .network(_, message): return message
        case let .io(message): return message
        }
    }

    /// 将底层错误包装为下载错误；`URLError` 保留原始错误码。
    static func wrap(_ error: Error) -> BunAssetDownloadError {
        if let urlError = error as? URLError {
            return .network(urlError.code.rawValue, urlError.localizedDescription)
        }
        return .io(error.localizedDescription)
    }
}

/// 运行时资产下载端口（测试可注入 fake）。
public protocol BunAssetDownloading: Sendable {
    /// 将 `url` 流式下载到 `destination`，文件不得超过 `maxBytes`。
    /// - Parameters:
    ///   - url: 资产地址。
    ///   - destination: 目标文件路径。
    ///   - maxBytes: 字节上限。
    ///   - timeout: 请求超时秒数。
    func download(
        _ url: URL,
        to destination: URL,
        maxBytes: Int64,
        timeout: TimeInterval
    ) async throws
}

/// 基于 `URLSession` ephemeral 配置的资产下载器；不缓存、不携带凭据、校验 HTTPS + `github.com`。
///
/// 目标文件已有未完成的普通文件时发送 `Range` 续传；服务器忽略范围返回 200 时自动从头覆盖。
/// 下载失败保留目标文件中的已写字节，供安装器保存到续传缓存并重试。
/// 响应体按 URLSession 数据回调分块写入，避免逐字节异步迭代。
public struct URLSessionBunAssetDownloader: BunAssetDownloading {
    /// 注入的测试会话；`nil` 时每次下载创建 ephemeral 会话。
    private let injectedSession: URLSession?

    /// 创建下载器。
    /// - Parameter session: 注入的 URLSession（测试可用 URLProtocol 桩）；省略时每次下载创建 ephemeral 会话。
    public init(session: URLSession? = nil) {
        self.injectedSession = session
    }

    /// 下载资产到目标路径；目标文件已有普通文件时尝试 Range 续传。
    public func download(
        _ url: URL,
        to destination: URL,
        maxBytes: Int64,
        timeout: TimeInterval
    ) async throws {
        try Task.checkCancellation()
        guard GitHubTrustedHosts.isTrustedInitialURL(url, trustedHost: "github.com") else {
            throw BunAssetDownloadError.untrustedURL
        }

        let fm = FileManager.default
        var existingBytes: Int64 = 0
        var canResume = false
        if fm.fileExists(atPath: destination.path) {
            var info = stat()
            if lstat(destination.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG {
                existingBytes = Int64(info.st_size)
                if existingBytes < 0 || existingBytes > maxBytes {
                    try? fm.removeItem(at: destination)
                    existingBytes = 0
                } else if existingBytes == maxBytes {
                    // 已满尺寸的旧文件可能来自失败重试或损坏缓存，丢弃后重新下载，
                    // 由安装器对新鲜下载做大小与 SHA-256 校验。
                    try? fm.removeItem(at: destination)
                    existingBytes = 0
                } else {
                    canResume = existingBytes > 0
                    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                }
            } else {
                try? fm.removeItem(at: destination)
            }
        }

        var didResetInvalidPartial = false
        while true {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = timeout
            request.setValue("PolyGate", forHTTPHeaderField: "User-Agent")
            if canResume {
                request.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
            }
            do {
                try await performAttempt(
                    request: request,
                    destination: destination,
                    maxBytes: maxBytes,
                    existingBytes: existingBytes,
                    canResume: canResume,
                    timeout: timeout
                )
                return
            } catch let fallback as AssetRangeFallback {
                switch fallback {
                case let .notSatisfiable(retryAfter):
                    if !didResetInvalidPartial {
                        resetPartial(destination: destination, existingBytes: &existingBytes, canResume: &canResume)
                        didResetInvalidPartial = true
                        continue
                    }
                    throw BunAssetDownloadError.httpStatus(416, retryAfter: retryAfter)
                case .mismatch:
                    if !didResetInvalidPartial {
                        resetPartial(destination: destination, existingBytes: &existingBytes, canResume: &canResume)
                        didResetInvalidPartial = true
                        continue
                    }
                    throw BunAssetDownloadError.io("续传响应范围与本地进度不一致")
                }
            }
        }
    }

    /// 丢弃旧的续传字节并回退一次无 Range 请求。
    private func resetPartial(destination: URL, existingBytes: inout Int64, canResume: inout Bool) {
        try? FileManager.default.removeItem(at: destination)
        existingBytes = 0
        canResume = false
    }

    /// 执行单次 HTTP 请求并把分块响应写入目标文件。
    private func performAttempt(
        request: URLRequest,
        destination: URL,
        maxBytes: Int64,
        existingBytes: Int64,
        canResume: Bool,
        timeout: TimeInterval
    ) async throws {
        let delegate = BunAssetTransferDelegate(
            destination: destination,
            maxBytes: maxBytes,
            existingBytes: existingBytes,
            canResume: canResume
        )
        let session = makeSession(timeout: timeout, delegate: delegate)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegate.start(continuation: continuation, task: task)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    /// 创建带专用代理的会话；注入会话保留其配置（含测试用 URLProtocol）。
    private func makeSession(timeout: TimeInterval, delegate: URLSessionDataDelegate) -> URLSession {
        if let injectedSession {
            return URLSession(
                configuration: injectedSession.configuration,
                delegate: delegate,
                delegateQueue: nil
            )
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = max(timeout, 300)
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    /// 解析 `Content-Range: bytes <start>-<end>/<total>` 的起始偏移。
    static func contentRangeStart(_ response: HTTPURLResponse) -> Int64? {
        guard let header = response.value(forHTTPHeaderField: "Content-Range") else {
            return nil
        }
        let parts = header.split(separator: " ")
        guard parts.count == 2, parts[0] == "bytes",
              let rangePart = parts.last?.split(separator: "/").first,
              let start = rangePart.split(separator: "-").first,
              let value = Int64(start) else {
            return nil
        }
        return value
    }

    /// 读取文件字节数。
    /// - Parameter url: 文件路径。
    /// - Returns: 字节数；读取失败返回 `nil`。
    static func fileSize(at url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attributes[.size] as? NSNumber else {
            return nil
        }
        return number.int64Value
    }
}

/// 续传响应与本地状态不匹配时触发一次回退的内部错误。
private enum AssetRangeFallback: Error {
    /// 服务器返回 416，需丢弃旧字节重新请求。
    case notSatisfiable(retryAfter: TimeInterval?)
    /// 206 响应的起始偏移与本地文件不一致。
    case mismatch
}

/// 将单次资产请求的响应体分块写入目标文件并校验大小上限。
private final class BunAssetTransferDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// 目标文件路径。
    private let destination: URL
    /// 允许的最大字节数。
    private let maxBytes: Int64
    /// 请求前本地已有字节数。
    private let existingBytes: Int64
    /// 本次请求是否携带 Range。
    private let canResume: Bool
    /// 重定向信任策略；每个请求独立创建，避免拒绝标记跨请求残留。
    private let redirectDelegate = GitHubRedirectPolicyDelegate(originHost: "github.com")
    /// 保护全部可变状态与文件句柄。
    private let lock = NSLock()
    /// 等待结果的调用方续体。
    private var continuation: CheckedContinuation<Void, Error>?
    /// 当前数据传输任务。
    private var task: URLSessionDataTask?
    /// 任务是否已经调用 `resume()`。
    private var resumed = false
    /// 是否收到取消请求。
    private var cancelled = false
    /// 是否已经完成并恢复续体。
    private var finished = false
    /// 写入目标文件的句柄。
    private var handle: FileHandle?
    /// 已写入的总字节数（含续传前缀）。
    private var totalBytes: Int64 = 0

    /// 创建单次请求代理。
    init(destination: URL, maxBytes: Int64, existingBytes: Int64, canResume: Bool) {
        self.destination = destination
        self.maxBytes = maxBytes
        self.existingBytes = existingBytes
        self.canResume = canResume
    }

    /// 绑定调用方续体并启动任务；若取消已在此前发生则直接抛出取消。
    func start(
        continuation: CheckedContinuation<Void, Error>,
        task: URLSessionDataTask
    ) {
        lock.lock()
        if finished {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        self.task = task
        if cancelled {
            completeLocked(.failure(CancellationError()))
            lock.unlock()
            return
        }
        resumed = true
        task.resume()
        lock.unlock()
    }

    /// 取消请求并立即以取消错误结束等待；任务尚未恢复时不再调用 `resume()`，
    /// 避免 Foundation 不保证回调导致续体挂起。
    func cancel() {
        lock.lock()
        cancelled = true
        if !finished {
            if let task, resumed {
                task.cancel()
            }
            completeLocked(.failure(CancellationError()))
        }
        lock.unlock()
    }

    /// 是否曾经拒绝过不受信任的重定向。
    private var didRejectRedirect: Bool {
        redirectDelegate.didRejectUntrustedRedirect
    }

    /// 响应头到达：校验最终地址与状态，并在接收正文前准备目标文件。
    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        if finished {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            completeLocked(.failure(BunAssetDownloadError.io("下载响应不是 HTTP 响应")))
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        if didRejectRedirect {
            completeLocked(.failure(BunAssetDownloadError.untrustedURL))
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        guard let finalURL = http.url,
              GitHubTrustedHosts.isTrustedRedirectURL(finalURL, originHost: "github.com") else {
            completeLocked(.failure(BunAssetDownloadError.untrustedURL))
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        var failure: Error?
        switch http.statusCode {
        case 416 where canResume:
            failure = AssetRangeFallback.notSatisfiable(retryAfter: parseRetryAfter(http))
        case 206 where canResume:
            guard let range = URLSessionBunAssetDownloader.contentRangeStart(http),
                  range == existingBytes else {
                failure = AssetRangeFallback.mismatch
                break
            }
            let expectedRemaining = http.expectedContentLength
            if expectedRemaining > 0, expectedRemaining > maxBytes - existingBytes {
                failure = BunAssetDownloadError.tooLarge
            } else {
                totalBytes = existingBytes
                failure = prepareHandleLocked(appendOffset: existingBytes)
            }
        case 200..<300:
            if http.expectedContentLength > 0, http.expectedContentLength > maxBytes {
                failure = BunAssetDownloadError.tooLarge
            } else {
                totalBytes = 0
                failure = prepareHandleLocked(appendOffset: 0)
            }
        default:
            failure = BunAssetDownloadError.httpStatus(
                http.statusCode,
                retryAfter: parseRetryAfter(http)
            )
        }
        if let failure {
            completeLocked(.failure(failure))
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        lock.unlock()
        completionHandler(.allow)
    }

    /// 分块接收正文并写入目标文件；累计超过上限立即取消。
    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        let chunk = Int64(data.count)
        if totalBytes > maxBytes || chunk > maxBytes - totalBytes {
            completeLocked(.failure(BunAssetDownloadError.tooLarge))
            lock.unlock()
            dataTask.cancel()
            return
        }
        totalBytes += chunk
        guard let handle else {
            completeLocked(.failure(BunAssetDownloadError.io("下载文件句柄缺失")))
            lock.unlock()
            dataTask.cancel()
            return
        }
        do {
            try handle.write(contentsOf: data)
        } catch {
            completeLocked(.failure(BunAssetDownloadError.io(error.localizedDescription)))
            lock.unlock()
            dataTask.cancel()
            return
        }
        lock.unlock()
    }

    /// 任务完成：同步关闭文件并返回结果；拒绝重定向的失败映射为不受信任来源。
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        guard let error else {
            guard handle != nil else {
                completeLocked(.failure(BunAssetDownloadError.io("下载响应缺失")))
                return
            }
            completeLocked(.success(()))
            return
        }
        if didRejectRedirect {
            completeLocked(.failure(BunAssetDownloadError.untrustedURL))
            return
        }
        if cancelled || Task.isCancelled {
            completeLocked(.failure(CancellationError()))
            return
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            completeLocked(.failure(CancellationError()))
            return
        }
        completeLocked(.failure(BunAssetDownloadError.wrap(error)))
    }

    /// 在重定向决策点委托信任策略校验目标主机。
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        redirectDelegate.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: request,
            completionHandler: completionHandler
        )
    }

    /// 打开目标文件并按偏移定位；返回错误而不抛出，便于持锁调用。
    private func prepareHandleLocked(appendOffset: Int64) -> BunAssetDownloadError? {
        let fm = FileManager.default
        if appendOffset == 0 {
            if canResume {
                try? fm.removeItem(at: destination)
            }
            if !fm.fileExists(atPath: destination.path) {
                guard fm.createFile(
                    atPath: destination.path,
                    contents: nil,
                    attributes: [.posixPermissions: 0o600]
                ) else {
                    return .io("无法创建下载文件：\(destination.path)")
                }
            }
        }
        guard let newHandle = try? FileHandle(forWritingTo: destination) else {
            return .io("无法打开下载文件：\(destination.path)")
        }
        do {
            if appendOffset > 0 {
                try newHandle.seek(toOffset: UInt64(appendOffset))
            } else {
                try newHandle.truncate(atOffset: 0)
            }
        } catch {
            try? newHandle.close()
            return .io(error.localizedDescription)
        }
        handle = newHandle
        return nil
    }

    /// 结束一次传输并恢复续体（调用方必须持锁）。
    private func completeLocked(_ result: Result<Void, Error>) {
        guard !finished else { return }
        finished = true
        var finalResult = result
        if let openHandle = handle {
            handle = nil
            switch result {
            case .success:
                do {
                    try openHandle.synchronize()
                    try openHandle.close()
                } catch {
                    finalResult = .failure(BunAssetDownloadError.io(error.localizedDescription))
                }
            case .failure:
                try? openHandle.close()
            }
        }
        guard let continuation else { return }
        self.continuation = nil
        lock.unlock()
        continuation.resume(with: finalResult)
        lock.lock()
    }
}

/// 解析 `Retry-After` 响应头（秒数或 HTTP 日期），结果限制在 0...30 秒。
private func parseRetryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
    guard let raw = response.value(forHTTPHeaderField: "Retry-After")?
        .trimmingCharacters(in: .whitespacesAndNewlines),
        !raw.isEmpty else {
        return nil
    }
    if let seconds = TimeInterval(raw), seconds.isFinite, seconds >= 0 {
        return min(seconds, 30)
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    guard let date = formatter.date(from: raw) else {
        return nil
    }
    return min(max(date.timeIntervalSinceNow, 0), 30)
}

/// 托管 Bun 运行时安装器：下载 → 字节数与 SHA-256 校验 → 解压 → 架构校验 → 自检。
public struct BunRuntimeInstaller: BunRuntimeInstalling {
    private let downloader: any BunAssetDownloading
    private let commandRunner: any RuntimeCommandRunning
    private let availableCapacity: @Sendable (URL) -> Int64?
    private let downloadTimeout: TimeInterval
    private let extractionTimeout: Duration
    private let verificationTimeout: Duration
    private let selfTestTimeout: Duration
    private let resumeCacheDirectory: URL?

    /// 创建安装器。
    /// - Parameters:
    ///   - downloader: 资产下载端口。
    ///   - commandRunner: 受控子进程执行端口（`ditto`/`lipo`/`bun --version`）。
    ///   - availableCapacity: 磁盘可用空间探测（测试注入）；返回 `nil` 表示未知，跳过预检。
    ///   - downloadTimeout: 单次请求超时秒数。
    ///   - extractionTimeout: 解压超时。
    ///   - verificationTimeout: 架构校验超时。
    ///   - selfTestTimeout: 自检超时。
    ///   - resumeCacheDirectory: 跨安装尝试保存未完成下载的私有续传目录（0700，文件 0600）；`nil` 仅在单次安装内重试。
    public init(
        downloader: any BunAssetDownloading = URLSessionBunAssetDownloader(),
        commandRunner: any RuntimeCommandRunning = ProcessRuntimeCommandRunner(),
        availableCapacity: @escaping @Sendable (URL) -> Int64? = BunRuntimeInstaller.defaultAvailableCapacity,
        downloadTimeout: TimeInterval = 15,
        extractionTimeout: Duration = .seconds(60),
        verificationTimeout: Duration = .seconds(10),
        selfTestTimeout: Duration = .seconds(5),
        resumeCacheDirectory: URL? = nil
    ) {
        self.downloader = downloader
        self.commandRunner = commandRunner
        self.availableCapacity = availableCapacity
        self.downloadTimeout = downloadTimeout
        self.extractionTimeout = extractionTimeout
        self.verificationTimeout = verificationTimeout
        self.selfTestTimeout = selfTestTimeout
        self.resumeCacheDirectory = resumeCacheDirectory
    }

    /// 安装运行时到 staging 目录。
    public func install(
        plan: BunRuntimePlan,
        architecture: BunRuntimeArchitecture,
        stagingDirectory: URL,
        onStage: @escaping @Sendable (BunRuntimeInstallStage) async -> Void
    ) async throws -> VerifiedBunRuntime {
        try Task.checkCancellation()
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: stagingDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw RuntimeManagementError(
                code: .installFailed,
                message: "暂存目录不存在：\(stagingDirectory.path)"
            )
        }
        let asset = plan.asset(for: architecture)
        guard asset.isTrustedSource else {
            throw RuntimeManagementError(
                code: .downloadFailed,
                message: "资产地址不在 https://github.com 白名单内：\(asset.url.absoluteString)",
                diagnostic: .untrustedSource
            )
        }
        guard SemVer(plan.version) != nil,
              asset.byteSize > 0, asset.byteSize <= Int64.max / 3,
              asset.sha256.count == 64 else {
            throw RuntimeManagementError(
                code: .downloadFailed,
                message: "运行时计划版本或资产元数据非法：\(plan.version)"
            )
        }
        let requiredBytes = asset.byteSize * 3
        if let capacity = availableCapacity(stagingDirectory), capacity < requiredBytes {
            throw RuntimeManagementError(
                code: .installFailed,
                message: "磁盘可用空间不足：需要约 \(Self.formatBytes(requiredBytes))，可用 \(Self.formatBytes(capacity))",
                diagnostic: .diskFull
            )
        }
        try Task.checkCancellation()

        let archiveURL = stagingDirectory.appendingPathComponent("download.zip", isDirectory: false)
        let resumeCacheFile = try prepareResumeCacheFile(for: asset)
        restoreCachedPartialIfValid(from: resumeCacheFile, to: archiveURL, byteSize: asset.byteSize)

        await onStage(.downloading)
        let maximumDownloadAttempts = 2
        var attempt = 1
        downloadLoop: while true {
            do {
                try await downloader.download(
                    asset.url,
                    to: archiveURL,
                    maxBytes: asset.byteSize,
                    timeout: downloadTimeout
                )
                break downloadLoop
            } catch is CancellationError {
                movePartialToResumeCache(from: archiveURL, to: resumeCacheFile, byteSize: asset.byteSize)
                throw CancellationError()
            } catch {
                let partialSize = URLSessionBunAssetDownloader.fileSize(at: archiveURL) ?? 0
                let hasPartial = partialSize > 0 && partialSize < asset.byteSize
                let isRetryable = Self.isRetryableDownloadFailure(error)
                if attempt < maximumDownloadAttempts, isRetryable, !Task.isCancelled {
                    do {
                        try await Task.sleep(for: Self.retryDelay(for: error))
                    } catch {
                        movePartialToResumeCache(from: archiveURL, to: resumeCacheFile, byteSize: asset.byteSize)
                        throw CancellationError()
                    }
                    do {
                        try Task.checkCancellation()
                    } catch {
                        movePartialToResumeCache(from: archiveURL, to: resumeCacheFile, byteSize: asset.byteSize)
                        throw CancellationError()
                    }
                    attempt += 1
                    continue downloadLoop
                }
                if Task.isCancelled {
                    movePartialToResumeCache(from: archiveURL, to: resumeCacheFile, byteSize: asset.byteSize)
                    throw CancellationError()
                }
                let diagnostic = Self.diagnostic(for: error)
                if diagnostic == .sizeLimitExceeded {
                    removeResumeCacheFile(resumeCacheFile)
                } else if hasPartial {
                    movePartialToResumeCache(from: archiveURL, to: resumeCacheFile, byteSize: asset.byteSize)
                }
                throw RuntimeManagementError(
                    code: .downloadFailed,
                    message: "下载托管 Bun 失败：\(error.localizedDescription)",
                    diagnostic: diagnostic
                )
            }
        }
        try Task.checkCancellation()
        guard let downloadedSize = URLSessionBunAssetDownloader.fileSize(at: archiveURL) else {
            throw RuntimeManagementError(code: .downloadFailed, message: "下载文件不存在：\(archiveURL.path)")
        }
        if downloadedSize > asset.byteSize {
            removeResumeCacheFile(resumeCacheFile)
            throw RuntimeManagementError(
                code: .downloadFailed,
                message: "下载文件超过大小上限（\(downloadedSize) > \(asset.byteSize) 字节）",
                diagnostic: .sizeLimitExceeded
            )
        }

        await onStage(.verifyingChecksum)
        guard downloadedSize == asset.byteSize else {
            movePartialToResumeCache(from: archiveURL, to: resumeCacheFile, byteSize: asset.byteSize)
            throw RuntimeManagementError(
                code: .checksumMismatch,
                message: "下载文件字节数不符：期望 \(asset.byteSize)，实际 \(downloadedSize)",
                diagnostic: .integrityMismatch
            )
        }
        let digest: String
        do {
            digest = try await UpdateChecksums.sha256Hex(of: archiveURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw RuntimeManagementError(
                code: .installFailed,
                message: "无法计算下载文件 SHA-256：\(error.localizedDescription)"
            )
        }
        guard digest.lowercased() == asset.sha256.lowercased() else {
            removeResumeCacheFile(resumeCacheFile)
            throw RuntimeManagementError(
                code: .checksumMismatch,
                message: "下载文件 SHA-256 不符：期望 \(asset.sha256)，实际 \(digest)",
                diagnostic: .integrityMismatch
            )
        }
        removeResumeCacheFile(resumeCacheFile)
        try Task.checkCancellation()

        await onStage(.extracting)
        let extractionRoot = stagingDirectory.appendingPathComponent("extract", isDirectory: true)
        try? fm.removeItem(at: extractionRoot)
        let dittoRequest = RuntimeCommandRequest(
            executableURL: URL(fileURLWithPath: "/usr/bin/ditto", isDirectory: false),
            arguments: ["-x", "-k", archiveURL.path, extractionRoot.path],
            workingDirectoryURL: stagingDirectory
        )
        let dittoResult: RuntimeCommandResult
        do {
            dittoResult = try await commandRunner.run(dittoRequest, timeout: extractionTimeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as RuntimeCommandError {
            switch error {
            case let .timedOut(output):
                throw RuntimeManagementError(
                    code: .archiveInvalid,
                    message: "解压托管 Bun 超时",
                    outputTail: output,
                    diagnostic: .archiveCorrupt
                )
            case let .launchFailed(message):
                throw RuntimeManagementError(
                    code: .archiveInvalid,
                    message: "无法启动解压工具：\(message)",
                    diagnostic: .archiveCorrupt
                )
            }
        }
        guard dittoResult.status == 0 else {
            throw RuntimeManagementError(
                code: .archiveInvalid,
                message: "解压托管 Bun 失败（退出码 \(dittoResult.status)）",
                outputTail: dittoResult.output,
                diagnostic: .archiveCorrupt
            )
        }
        guard let extractedBinary = Self.locateExtractedBinary(
            architecture: architecture,
            extractionRoot: extractionRoot
        ) else {
            throw RuntimeManagementError(
                code: .archiveInvalid,
                message: "压缩包内未找到普通文件 bun 可执行文件",
                diagnostic: .archiveCorrupt
            )
        }
        let stagedBinary = stagingDirectory.appendingPathComponent("bun", isDirectory: false)
        if fm.fileExists(atPath: stagedBinary.path) {
            try? fm.removeItem(at: stagedBinary)
        }
        do {
            try fm.moveItem(at: extractedBinary, to: stagedBinary)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stagedBinary.path)
        } catch {
            throw RuntimeManagementError(
                code: .archiveInvalid,
                message: "无法准备 bun 可执行文件：\(error.localizedDescription)",
                diagnostic: .archiveCorrupt
            )
        }
        try? fm.removeItem(at: archiveURL)
        try? fm.removeItem(at: extractionRoot)
        try Task.checkCancellation()

        await onStage(.verifyingArchitecture)
        let lipoRequest = RuntimeCommandRequest(
            executableURL: URL(fileURLWithPath: "/usr/bin/lipo", isDirectory: false),
            arguments: ["-archs", stagedBinary.path],
            workingDirectoryURL: stagingDirectory
        )
        let lipoResult: RuntimeCommandResult
        do {
            lipoResult = try await commandRunner.run(lipoRequest, timeout: verificationTimeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as RuntimeCommandError {
            switch error {
            case let .timedOut(output):
                throw RuntimeManagementError(
                    code: .archMismatch,
                    message: "校验 bun 架构超时",
                    outputTail: output,
                    diagnostic: .architectureMismatch
                )
            case let .launchFailed(message):
                throw RuntimeManagementError(
                    code: .archMismatch,
                    message: "无法启动 lipo：\(message)",
                    diagnostic: .architectureMismatch
                )
            }
        }
        guard lipoResult.status == 0 else {
            throw RuntimeManagementError(
                code: .archMismatch,
                message: "lipo 无法读取 bun 架构（退出码 \(lipoResult.status)）",
                outputTail: lipoResult.output,
                diagnostic: .architectureMismatch
            )
        }
        let tokens = lipoResult.output
            .split(whereSeparator: { $0.isWhitespace })
            .map { String($0).lowercased() }
        let accepted = Self.acceptedArchitectureTokens(for: architecture)
        guard tokens.contains(where: { accepted.contains($0) }) else {
            throw RuntimeManagementError(
                code: .archMismatch,
                message: "bun 可执行文件架构不匹配：需要 \(architecture.rawValue)，实际 \(lipoResult.output.trimmingCharacters(in: .whitespacesAndNewlines))",
                outputTail: lipoResult.output,
                diagnostic: .architectureMismatch
            )
        }
        try Task.checkCancellation()

        await onStage(.selfTesting)
        let selfTestRequest = RuntimeCommandRequest(
            executableURL: stagedBinary,
            arguments: ["-e", Self.selfTestScript],
            workingDirectoryURL: stagingDirectory
        )
        let versionResult: RuntimeCommandResult
        do {
            versionResult = try await commandRunner.run(selfTestRequest, timeout: selfTestTimeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as RuntimeCommandError {
            switch error {
            case let .timedOut(output):
                throw RuntimeManagementError(
                    code: .selfTestFailed,
                    message: "bun 运行时自检超时",
                    outputTail: output,
                    diagnostic: .selfTestFailure
                )
            case let .launchFailed(message):
                throw RuntimeManagementError(
                    code: .selfTestFailed,
                    message: "无法启动 bun 自检：\(message)",
                    diagnostic: .selfTestFailure
                )
            }
        }
        guard versionResult.status == 0 else {
            throw RuntimeManagementError(
                code: .selfTestFailed,
                message: "bun 运行时自检退出码非零（\(versionResult.status)）",
                outputTail: versionResult.output,
                diagnostic: .selfTestFailure
            )
        }
        let outputLines = versionResult.output
            .split(whereSeparator: { $0.isNewline })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        let reportedVersion = outputLines.last(where: { $0 == plan.version })
            ?? outputLines.first(where: { !$0.isEmpty })
            ?? ""
        guard !plan.version.isEmpty, reportedVersion == plan.version else {
            throw RuntimeManagementError(
                code: .selfTestFailed,
                message: "bun 自检版本不符：期望 \(plan.version)，实际 \(reportedVersion)",
                outputTail: versionResult.output,
                diagnostic: .selfTestFailure
            )
        }
        try Task.checkCancellation()
        return VerifiedBunRuntime(binaryURL: stagedBinary, version: plan.version)
    }

    // MARK: - 辅助

    /// 是否属于可重试的瞬时下载失败（408/429/5xx 或瞬时网络失败）。
    private static func isRetryableDownloadFailure(_ error: Error) -> Bool {
        if let assetError = error as? BunAssetDownloadError {
            switch assetError {
            case let .httpStatus(code, _):
                return code == 408 || code == 429 || (500...599).contains(code)
            case .untrustedURL, .tooLarge:
                return false
            case .io, .network:
                break
            }
        }
        switch diagnostic(for: error) {
        case .networkDNS, .networkConnection, .networkTimeout, .tlsFailure:
            return true
        default:
            return false
        }
    }

    /// 重试前的退避等待；优先遵循服务器 `Retry-After`，其余瞬时失败短暂等待。
    private static func retryDelay(for error: Error) -> Duration {
        if let assetError = error as? BunAssetDownloadError,
           case let .httpStatus(_, retryAfter: retryAfter) = assetError {
            let seconds = min(max(retryAfter ?? 0.25, 0), 30)
            return .milliseconds(Int(seconds * 1000))
        }
        return .milliseconds(200)
    }

    /// 将下载错误映射为结构化诊断。
    private static func diagnostic(for error: Error) -> RuntimeFailureDiagnostic? {
        if let assetError = error as? BunAssetDownloadError {
            switch assetError {
            case .untrustedURL:
                return .untrustedSource
            case .httpStatus:
                return .httpError
            case .tooLarge:
                return .sizeLimitExceeded
            case let .network(code, message):
                switch URLError.Code(rawValue: code) {
                case .timedOut:
                    return .networkTimeout
                case .cannotFindHost, .dnsLookupFailed:
                    return .networkDNS
                case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost:
                    return .networkConnection
                case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                     .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired:
                    return .tlsFailure
                default:
                    return RuntimeFailureDiagnostic.classify(message: message)
                }
            case .io(let message):
                return RuntimeFailureDiagnostic.classify(message: message)
            }
        }
        return RuntimeFailureDiagnostic.classify(message: error.localizedDescription)
    }

    /// 准备续传缓存文件路径；存在续传目录时确保其为私有普通目录（0700）且缓存文件路径受约束。
    private func prepareResumeCacheFile(for asset: BunRuntimeAsset) throws -> URL? {
        guard let directory = resumeCacheDirectory else {
            return nil
        }
        let fm = FileManager.default
        var info = stat()
        if lstat(directory.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR else {
                throw RuntimeManagementError(
                    code: .installFailed,
                    message: "续传缓存路径不是普通目录：\(directory.path)"
                )
            }
            do {
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            } catch {
                // 续传缓存属于纯优化；收紧权限失败时退化为仅单次安装内重试，不阻断安装。
                return nil
            }
        } else {
            do {
                try fm.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            } catch {
                // 续传缓存创建失败时不阻断安装，退化为不跨尝试保存部分下载。
                return nil
            }
        }
        let normalized = asset.sha256.lowercased()
        guard normalized.count == 64,
              normalized.allSatisfy({ $0.isHexDigit }) else {
            throw RuntimeManagementError(code: .downloadFailed, message: "运行时计划资产校验和非十六进制")
        }
        return directory.appendingPathComponent("\(normalized).partial", isDirectory: false)
    }

    /// 将续传缓存中的有效未完成文件恢复到暂存下载目标；损坏/超限/符号链接缓存直接删除。
    private func restoreCachedPartialIfValid(from cacheFile: URL?, to archiveURL: URL, byteSize: Int64) {
        guard let cacheFile else { return }
        let fm = FileManager.default
        var info = stat()
        guard lstat(cacheFile.path, &info) == 0 else { return }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            try? fm.removeItem(at: cacheFile)
            return
        }
        let size = Int64(info.st_size)
        guard size > 0, size < byteSize else {
            try? fm.removeItem(at: cacheFile)
            return
        }
        if fm.fileExists(atPath: archiveURL.path) {
            try? fm.removeItem(at: archiveURL)
        }
        do {
            try fm.copyItem(at: cacheFile, to: archiveURL)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archiveURL.path)
        } catch {
            try? fm.removeItem(at: archiveURL)
        }
    }

    /// 将已写出的未完成下载原子保存到续传缓存；失败不影响原始下载错误。
    private func movePartialToResumeCache(from archiveURL: URL, to cacheFile: URL?, byteSize: Int64) {
        guard let cacheFile else { return }
        let fm = FileManager.default
        let size = URLSessionBunAssetDownloader.fileSize(at: archiveURL) ?? 0
        guard size > 0, size < byteSize else {
            if size >= byteSize {
                removeResumeCacheFile(cacheFile)
            }
            return
        }
        if rename(archiveURL.path, cacheFile.path) == 0 {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheFile.path)
            return
        }
        // 跨卷等无法直接重命名的场景回退为临时文件拷贝后原子替换。
        let directory = cacheFile.deletingLastPathComponent()
        let tempURL = directory.appendingPathComponent(".\(cacheFile.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try fm.copyItem(at: archiveURL, to: tempURL)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
            if rename(tempURL.path, cacheFile.path) != 0 {
                try? fm.removeItem(at: tempURL)
            }
        } catch {
            try? fm.removeItem(at: tempURL)
        }
    }

    /// 删除续传缓存文件（不存在或删除失败均忽略）。
    private func removeResumeCacheFile(_ cacheFile: URL?) {
        guard let cacheFile else { return }
        try? FileManager.default.removeItem(at: cacheFile)
    }

    /// 定位压缩包内的 `bun` 可执行文件，要求普通文件且真实路径位于解压根目录内。
    /// - Parameters:
    ///   - architecture: 目标架构。
    ///   - extractionRoot: 解压根目录。
    /// - Returns: 校验通过的二进制路径；不存在则 `nil`。
    static func locateExtractedBinary(
        architecture: BunRuntimeArchitecture,
        extractionRoot: URL
    ) -> URL? {
        let topDirectory = architecture == .arm64 ? "bun-darwin-aarch64" : "bun-darwin-x64"
        let candidates = [
            extractionRoot.appendingPathComponent(topDirectory, isDirectory: true)
                .appendingPathComponent("bun", isDirectory: false),
            extractionRoot.appendingPathComponent("bun", isDirectory: false),
        ]
        let rootResolved = extractionRoot.standardizedFileURL.resolvingSymlinksInPath().path
        for candidate in candidates {
            var info = stat()
            guard lstat(candidate.path, &info) == 0 else { continue }
            guard (info.st_mode & S_IFMT) == S_IFREG else { continue }
            let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath().path
            guard resolved.hasPrefix(rootResolved + "/") else { continue }
            return candidate
        }
        return nil
    }

    /// 运行时自检脚本：离线验证 fs、AsyncLocalStorage、fetch 与 Bun 全局对象，最后输出版本号。
    static let selfTestScript = """
    import { AsyncLocalStorage } from "node:async_hooks";
    import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
    import { tmpdir } from "node:os";
    import { join } from "node:path";
    const dir = mkdtempSync(join(tmpdir(), "polygate-selftest-"));
    try {
      const file = join(dir, "probe.txt");
      writeFileSync(file, "polygate");
      if (readFileSync(file, "utf8") !== "polygate") throw new Error("fs self-test failed");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
    const als = new AsyncLocalStorage();
    await als.run("polygate", async () => {
      await Promise.resolve();
      if (als.getStore() !== "polygate") throw new Error("AsyncLocalStorage self-test failed");
    });
    const response = await fetch("data:text/plain,polygate");
    if ((await response.text()) !== "polygate") throw new Error("fetch self-test failed");
    if (typeof Bun === "undefined" || typeof Bun.version !== "string") {
      throw new Error("Bun runtime self-test failed");
    }
    console.log(Bun.version);
    """

    /// 架构校验接受的 `lipo` 输出 token。
    /// - Parameter architecture: 目标架构。
    /// - Returns: 可接受的 token 集合（SSA 兼容架构以 `arm64e` 表示）。
    static func acceptedArchitectureTokens(for architecture: BunRuntimeArchitecture) -> Set<String> {
        switch architecture {
        case .arm64: return ["arm64", "arm64e"]
        case .x64: return ["x86_64"]
        }
    }

    /// 默认磁盘可用空间探针（`volumeAvailableCapacityForImportantUsage`）。
    /// - Parameter url: 暂存目录。
    /// - Returns: 可用字节数；无法读取返回 `nil`。
    public static func defaultAvailableCapacity(for url: URL) -> Int64? {
        var probe = url
        let fm = FileManager.default
        while !fm.fileExists(atPath: probe.path), probe.path != "/" {
            probe = probe.deletingLastPathComponent()
        }
        guard let values = try? probe.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ) else {
            return nil
        }
        return values.volumeAvailableCapacityForImportantUsage
    }

    /// 人类可读字节数。
    /// - Parameter bytes: 字节数。
    /// - Returns: 格式化文本。
    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
