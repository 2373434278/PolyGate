import Foundation
import PolyGateCore
import PolyGateDomain

/// `/mcp` 请求验票端口：由 HTTP 适配器依赖，测试可注入假实现。
public protocol IngressAuthenticating: Sendable {
    /// 根据 Authorization 头解析调用者上下文；缺失或无效时返回 nil。
    func authenticate(authorizationHeader: String?) async -> CallerContext?
}

/// `/mcp` 每个请求的验票入口：解析 HTTP `Authorization: Bearer <token>` 头并查询凭据仓库。
public struct IngressAuthenticator: IngressAuthenticating {
    private let tokenVault: any TokenVaulting

    /// 绑定负责验票的凭据仓库。
    /// - Parameter tokenVault: 保存入口静态 token 与短期调用 token 的仓库。
    public init(tokenVault: any TokenVaulting) {
        self.tokenVault = tokenVault
    }

    /// 返回 `CallerContext` 或 nil（对应 HTTP 401 `{"error":"unauthorized"}`，不发送 `WWW-Authenticate`）。
    public func authenticate(authorizationHeader: String?) async -> CallerContext? {
        guard let token = Self.bearerToken(from: authorizationHeader) else { return nil }
        return await tokenVault.resolveToken(token)
    }

    /// 从 `Authorization` 头提取 Bearer token；缺失、前缀不符或 token 为空时返回 nil。
    /// 认证方案（`Bearer`）按 RFC 9110 大小写不敏感比较，token 本身保持原样。
    static func bearerToken(from authorizationHeader: String?) -> String? {
        guard let header = authorizationHeader else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "Bearer "
        guard let schemeRange = trimmed.range(of: prefix, options: [.anchored, .caseInsensitive]) else {
            return nil
        }
        let token = String(trimmed[schemeRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }
}
