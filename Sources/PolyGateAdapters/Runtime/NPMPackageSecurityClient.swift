import Foundation
import PolyGateCore
import PolyGateDomain

/// 基于 npm registry 元数据与安全公告接口的插件依赖安全检查器。
///
/// 配置与依赖版本固定且 `--ignore-scripts` 仍不足以阻止恶意 npm 发布；在物化前强制检查
/// 发布冷静期、弃用标记与 npm advisories，任何检查失败或响应非法都失败关闭。
public struct NPMPackageSecurityClient: PluginPackageSecurityChecking {
    /// 官方 npm registry 基础地址。
    public static let officialRegistryURLString = "https://registry.npmjs.org"
    /// 默认最短发布冷静期（48 小时，对齐 magpie 的 settle 窗口）。
    public static let defaultMinimumReleaseAge: TimeInterval = 48 * 60 * 60
    /// 默认请求超时（秒）。
    public static let defaultTimeoutSeconds: TimeInterval = 15
    /// 安全公告响应大小上限（2 MiB）。
    public static let defaultMaximumResponseBytes = 2 * 1024 * 1024
    /// 包元数据响应大小上限（32 MiB）：npm packument 包含全部版本，热门包可能远超 2 MiB。
    public static let defaultMaximumMetadataResponseBytes = 32 * 1024 * 1024

    private let session: URLSession
    private let registryBaseURL: URL?
    private let minimumReleaseAge: TimeInterval
    private let timeout: TimeInterval
    private let maximumResponseBytes: Int
    private let maximumMetadataResponseBytes: Int
    private let now: @Sendable () -> Date

    /// 创建安全检查器。
    /// - Parameters:
    ///   - session: 注入的 URLSession；省略时使用 ephemeral 配置。
    ///   - registryBaseURL: npm registry 地址；省略时使用官方 HTTPS 地址。
    ///   - minimumReleaseAge: 版本发布后必须经过的最短时间（秒）。
    ///   - timeout: 单次请求超时与资源超时。
    ///   - maximumResponseBytes: 安全公告响应大小上限。
    ///   - maximumMetadataResponseBytes: 包元数据响应大小上限。
    ///   - now: 当前时间提供者（测试可注入固定值）。
    public init(
        session: URLSession? = nil,
        registryBaseURL: URL? = nil,
        minimumReleaseAge: TimeInterval = NPMPackageSecurityClient.defaultMinimumReleaseAge,
        timeout: TimeInterval = NPMPackageSecurityClient.defaultTimeoutSeconds,
        maximumResponseBytes: Int = NPMPackageSecurityClient.defaultMaximumResponseBytes,
        maximumMetadataResponseBytes: Int = NPMPackageSecurityClient.defaultMaximumMetadataResponseBytes,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = timeout
            configuration.timeoutIntervalForResource = timeout * 2
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.urlCache = nil
            self.session = URLSession(configuration: configuration)
        }
        self.registryBaseURL = registryBaseURL ?? Self.makeOfficialRegistryBaseURL()
        self.minimumReleaseAge = max(0, minimumReleaseAge)
        self.timeout = timeout
        self.maximumResponseBytes = max(1, maximumResponseBytes)
        self.maximumMetadataResponseBytes = max(1, maximumMetadataResponseBytes)
        self.now = now
    }

    /// 官方地址由公开常量构造，避免强制解包并保持唯一来源。
    private static func makeOfficialRegistryBaseURL() -> URL? {
        URL(string: officialRegistryURLString)
    }

    /// 检查发布冷静期、弃用标记与安全公告。
    public func verifyPackage(package: String, version: String) async throws {
        try Task.checkCancellation()
        let baseURL = try requireBaseURL()
        let metadataURL = try makeMetadataURL(baseURL: baseURL, package: package)
        let advisoryURL = try makeAdvisoryURL(baseURL: baseURL)
        let advisoryRequest = try makeAdvisoryRequest(url: advisoryURL, package: package, version: version)
        let metadataRequest = makeGETRequest(url: metadataURL)
        async let metadataFetch = fetchData(
            metadataRequest,
            maximumBytes: maximumMetadataResponseBytes,
            notFoundDiagnostic: .packageNotFound
        )
        async let advisoryFetch = fetchData(
            advisoryRequest,
            maximumBytes: maximumResponseBytes,
            notFoundDiagnostic: .httpError
        )
        let metadataData = try await metadataFetch
        try checkReleaseMetadata(
            data: metadataData,
            package: package,
            version: version
        )
        let advisoryData = try await advisoryFetch
        try checkAdvisories(data: advisoryData, package: package, version: version)
    }

    // MARK: - URL 构造

    /// 返回规范化的 registry 基础地址（仅接受 HTTPS）；未配置或非法时失败关闭。
    private func requireBaseURL() throws -> String {
        guard let registryBaseURL,
              let scheme = registryBaseURL.scheme?.lowercased(),
              scheme == "https",
              let host = registryBaseURL.host,
              !host.isEmpty else {
            throw PluginManagementError(
                code: .pluginSecurityCheckFailed,
                message: "npm registry 地址非法或缺失",
                diagnostic: .untrustedSource
            )
        }
        var normalized = registryBaseURL.absoluteString
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    /// 构造包元数据 GET 地址（保留 scope 下的斜杠路径）。
    private func makeMetadataURL(baseURL: String, package: String) throws -> URL {
        let relative = package.split(separator: "/").map { component -> String in
            component.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(component)
        }.joined(separator: "/")
        guard let url = URL(string: baseURL + "/" + relative) else {
            throw PluginManagementError(
                code: .pluginSecurityCheckFailed,
                message: "无法构造 npm 包元数据地址：\(package)",
                diagnostic: .untrustedSource
            )
        }
        return url
    }

    /// 构造 advisories bulk POST 地址。
    private func makeAdvisoryURL(baseURL: String) throws -> URL {
        guard let url = URL(
            string: baseURL + "/-/npm/v1/security/advisories/bulk"
        ) else {
            throw PluginManagementError(
                code: .pluginSecurityCheckFailed,
                message: "无法构造 npm 安全公告地址",
                diagnostic: .untrustedSource
            )
        }
        return url
    }

    // MARK: - 元数据与公告校验

    /// 校验目标版本存在、未弃用且发布已超过最短冷静期。
    private func checkReleaseMetadata(data: Data, package: String, version: String) throws {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw PluginManagementError(
                code: .pluginSecurityCheckFailed,
                message: "npm 包元数据 JSON 无法解析：\(error.localizedDescription)"
            )
        }
        guard let root = object as? [String: Any] else {
            throw PluginManagementError(
                code: .pluginSecurityCheckFailed,
                message: "npm 包元数据不是 JSON 对象"
            )
        }
        guard let versions = root["versions"] as? [String: Any],
              let versionInfo = versions[version] as? [String: Any] else {
            throw PluginManagementError(
                code: .pluginSecurityRejected,
                message: "npm registry 中不存在版本 \(package)@\(version)",
                diagnostic: .versionNotFound
            )
        }
        if let rawDeprecated = versionInfo["deprecated"], !(rawDeprecated is NSNull) {
            let deprecated: String?
            if let string = rawDeprecated as? String {
                deprecated = string.isEmpty ? nil : string
            } else if let flag = rawDeprecated as? Bool {
                deprecated = flag ? "true" : nil
            } else {
                deprecated = "true"
            }
            if let deprecated {
                throw PluginManagementError(
                    code: .pluginSecurityRejected,
                    message: "\(package)@\(version) 已被弃用：\(deprecated)",
                    diagnostic: .securityPolicyRejected
                )
            }
        }
        guard let times = root["time"] as? [String: Any],
              let publishedRaw = times[version] as? String,
              let publishedAt = PluginCatalogValidator.parseTimestamp(publishedRaw) else {
            throw PluginManagementError(
                code: .pluginSecurityCheckFailed,
                message: "npm 包元数据缺少 \(package)@\(version) 的发布时间"
            )
        }
        let age = now().timeIntervalSince(publishedAt)
        guard age >= minimumReleaseAge else {
            throw PluginManagementError(
                code: .pluginSecurityRejected,
                message: "\(package)@\(version) 发布时间不足最短冷静期（需 \(Int(minimumReleaseAge)) 秒，当前 \(max(0, Int(age))) 秒）",
                diagnostic: .securityPolicyRejected
            )
        }
    }

    /// 校验 npm advisories bulk 响应；任一非空公告列表即拒绝安装。
    private func checkAdvisories(data: Data, package: String, version: String) throws {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw PluginManagementError(
                code: .pluginSecurityCheckFailed,
                message: "npm 安全公告响应 JSON 无法解析：\(error.localizedDescription)"
            )
        }
        guard let root = object as? [String: Any] else {
            throw PluginManagementError(
                code: .pluginSecurityCheckFailed,
                message: "npm 安全公告响应不是 JSON 对象"
            )
        }
        for (key, value) in root {
            guard let entries = value as? [[String: Any]] else {
                throw PluginManagementError(
                    code: .pluginSecurityCheckFailed,
                    message: "npm 安全公告响应中 \(key) 的条目格式非法"
                )
            }
            guard let first = entries.first else { continue }
            let title = first["title"] as? String ?? "未命名公告"
            let severity = first["severity"] as? String ?? "unknown"
            throw PluginManagementError(
                code: .pluginSecurityRejected,
                message: "\(package)@\(version) 命中 npm 安全公告（\(key)，\(severity)）：\(title)",
                diagnostic: .securityPolicyRejected
            )
        }
    }

    // MARK: - HTTP

    /// 构造绕过缓存的 GET 请求。
    private func makeGETRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("PolyGate", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// 构造 advisories bulk POST 请求。
    private func makeAdvisoryRequest(url: URL, package: String, version: String) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("PolyGate", forHTTPHeaderField: "User-Agent")
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: [package: [version]])
        } catch {
            throw PluginManagementError(
                code: .pluginSecurityCheckFailed,
                message: "无法构造 npm 安全公告请求：\(error.localizedDescription)"
            )
        }
        return request
    }

    /// 以分块接收方式下载限长响应，并把网络/状态码错误映射为失败关闭的安全检查错误。
    /// - Parameters:
    ///   - request: 待执行的请求。
    ///   - maximumBytes: 响应体最大字节数。
    ///   - notFoundDiagnostic: HTTP 404 时使用的诊断分类（区分包元数据与安全公告接口）。
    private func fetchData(
        _ request: URLRequest,
        maximumBytes: Int,
        notFoundDiagnostic: RuntimeFailureDiagnostic
    ) async throws -> Data {
        let collector = BoundedHTTPResponseCollector(maximumBytes: maximumBytes)
        let task = session.dataTask(with: request)
        task.delegate = collector
        let data: Data
        do {
            data = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    collector.attach(task: task, continuation: continuation)
                }
            } onCancel: {
                collector.requestCancellation()
            }
        } catch let error as BoundedFetchError {
            switch error {
            case .responseTooLarge:
                throw PluginManagementError(
                    code: .pluginSecurityCheckFailed,
                    message: "npm 安全检查响应超过大小上限",
                    diagnostic: .sizeLimitExceeded
                )
            case .invalidResponse:
                throw PluginManagementError(
                    code: .pluginSecurityCheckFailed,
                    message: "npm 安全检查响应非法"
                )
            }
        } catch {
            if Task.isCancelled || Self.isCancellation(error) {
                throw CancellationError()
            }
            throw PluginManagementError(
                code: .pluginSecurityCheckFailed,
                message: "npm 安全检查请求失败：\(error.localizedDescription)",
                diagnostic: Self.networkDiagnostic(error)
            )
        }
        guard let http = collector.response as? HTTPURLResponse else {
            throw PluginManagementError(
                code: .pluginSecurityCheckFailed,
                message: "npm 安全检查响应非法"
            )
        }
        guard let expectedHost = request.url?.host?.lowercased(),
              let actualHost = http.url?.host?.lowercased(),
              http.url?.scheme?.lowercased() == "https",
              (http.url?.port ?? 443) == (request.url?.port ?? 443),
              actualHost == expectedHost else {
            throw PluginManagementError(
                code: .pluginSecurityCheckFailed,
                message: "npm 安全检查响应主机不受信任：\(http.url?.host ?? "unknown")",
                diagnostic: .untrustedSource
            )
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PluginManagementError(
                code: .pluginSecurityCheckFailed,
                message: "npm 安全检查 HTTP \(http.statusCode)",
                diagnostic: http.statusCode == 404 ? notFoundDiagnostic : .httpError
            )
        }
        return data
    }

    /// 将网络层错误映射为稳定的诊断分类。
    private static func networkDiagnostic(_ error: Error) -> RuntimeFailureDiagnostic? {
        if let urlError = error as? URLError {
            switch urlError.code {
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
                break
            }
        }
        return RuntimeFailureDiagnostic.classify(message: error.localizedDescription)
    }

    /// 判断底层网络错误是否由取消引起。
    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }
}

/// 限长 HTTP 响应收集错误。
private enum BoundedFetchError: Error, Sendable {
    /// 响应超过字节上限。
    case responseTooLarge
    /// 响应不是 HTTP 响应。
    case invalidResponse
}

/// 基于 `URLSessionDataDelegate` 的限长响应收集器：按到达的 chunk 累计，超限时立即取消任务。
///
/// 状态由 `lock` 保护，所有回调与 continuation 读写都在锁内完成。
private final class BoundedHTTPResponseCollector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let maximumBytes: Int
    private var data = Data()
    private var storedResponse: URLResponse?
    private var exceeded = false
    private var finished = false
    private var cancelRequested = false
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<Data, Error>?

    /// 创建收集器。
    init(maximumBytes: Int) {
        self.maximumBytes = max(1, maximumBytes)
    }

    /// 最近一次响应对象。
    var response: URLResponse? {
        lock.lock()
        defer { lock.unlock() }
        return storedResponse
    }

    /// 绑定任务、等待者并启动请求；若此前已请求取消则在启动后立即取消，确保完成回调必然送达。
    func attach(task: URLSessionDataTask, continuation: CheckedContinuation<Data, Error>) {
        lock.lock()
        self.task = task
        self.continuation = continuation
        let shouldCancel = cancelRequested
        task.resume()
        if shouldCancel {
            task.cancel()
        }
        lock.unlock()
    }

    /// 拒绝所有重定向，避免在最终主机校验前向未受信任主机发送请求。
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    /// 请求取消（来自任务取消回调；任务尚未绑定时记录待取消标记）。
    func requestCancellation() {
        lock.lock()
        cancelRequested = true
        let task = task
        lock.unlock()
        task?.cancel()
    }

    /// 接收响应头：记录响应并在声明长度超限时立即取消任务。
    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        storedResponse = response
        let isTooLarge = response.expectedContentLength > Int64(maximumBytes)
        if isTooLarge {
            exceeded = true
        }
        lock.unlock()
        if isTooLarge {
            dataTask.cancel()
        }
        completionHandler(.allow)
    }

    /// 接收响应数据分块；超过上限时标记超限并取消任务。
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if finished || exceeded {
            lock.unlock()
            return
        }
        if data.count > maximumBytes - self.data.count {
            exceeded = true
            lock.unlock()
            dataTask.cancel()
            return
        }
        self.data.append(data)
        lock.unlock()
    }

    /// 任务完成：按超限、错误、非法响应或成功结果恢复等待者。
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let continuation = continuation
        self.continuation = nil
        self.task = nil
        let response = storedResponse
        let payload = data
        let wasExceeded = exceeded
        lock.unlock()
        guard let continuation else { return }
        if wasExceeded {
            continuation.resume(throwing: BoundedFetchError.responseTooLarge)
        } else if let error {
            continuation.resume(throwing: error)
        } else if response == nil {
            continuation.resume(throwing: BoundedFetchError.invalidResponse)
        } else {
            continuation.resume(returning: payload)
        }
    }
}
