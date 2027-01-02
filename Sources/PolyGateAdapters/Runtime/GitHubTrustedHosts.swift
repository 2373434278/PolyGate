import Foundation

/// GitHub 下载与更新请求的受信任主机校验。
///
/// 初始请求 URL 必须严格匹配预期主机；GitHub 会用 302 把发布资产重定向到其 CDN 域，
/// 因此重定向目标只允许显式列出的 GitHub 资产主机，其余一律失败关闭。
enum GitHubTrustedHosts {
    /// 允许作为重定向目标的 GitHub 主机集合。
    static let redirectHosts: Set<String> = [
        "github.com",
        "api.github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com"
    ]

    /// 校验初始请求 URL：必须为 HTTPS 且主机精确等于预期主机。
    /// - Parameters:
    ///   - url: 初始请求 URL。
    ///   - trustedHost: 预期主机名（小写）。
    /// - Returns: 是否受信任。
    static func isTrustedInitialURL(_ url: URL, trustedHost: String) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return host == trustedHost.lowercased()
    }

    /// 校验跟随重定向后的最终 URL：必须为 HTTPS 且主机等于来源主机或属于 GitHub 白名单。
    /// - Parameters:
    ///   - url: 响应最终 URL。
    ///   - originHost: 初始请求的预期主机名（小写）。
    /// - Returns: 是否受信任。
    static func isTrustedRedirectURL(_ url: URL, originHost: String) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return host == originHost.lowercased() || redirectHosts.contains(host)
    }
}
