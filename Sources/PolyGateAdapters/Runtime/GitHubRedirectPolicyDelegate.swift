import Foundation

/// 在重定向决策点校验目标的 GitHub 任务代理，避免跟随不受信任的主机或明文协议。
///
/// 所有可变状态由 `lock` 保护；拒绝标记在重定向回调中写入、在下载完成后读取。
final class GitHubRedirectPolicyDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    /// 初始请求的预期主机名（小写）。
    private let originHost: String
    /// 保护 `rejectedUntrustedRedirect` 的锁。
    private let lock = NSLock()
    /// 是否曾拒绝过不受信任的重定向。
    private var rejectedUntrustedRedirect = false

    /// 创建代理。
    /// - Parameter originHost: 初始请求的预期主机名。
    init(originHost: String) {
        self.originHost = originHost.lowercased()
        super.init()
    }

    /// 是否曾拒绝过不受信任的重定向。
    var didRejectUntrustedRedirect: Bool {
        lock.lock()
        defer { lock.unlock() }
        return rejectedUntrustedRedirect
    }

    /// 仅允许 HTTPS 且主机在 GitHub 白名单内的重定向；其余在发出请求前拒绝。
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              GitHubTrustedHosts.isTrustedRedirectURL(url, originHost: originHost) else {
            lock.lock()
            rejectedUntrustedRedirect = true
            lock.unlock()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
