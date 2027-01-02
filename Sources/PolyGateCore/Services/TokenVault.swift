import Foundation
import PolyGateDomain

/// 凭据仓库（actor）：
/// - 静态外部 token（`config.json` 的 `ingressToken`）→ `CallerContext(source: .external, path: [])`
/// - 每次调用的短期 token（32 随机字节 base64url 无填充）→
///   `CallerContext(source: .agent(目标 id), parentInvocationID: 该调用 id, path: 该调用 path)`
public actor TokenVault: TokenVaulting {
    /// 短期 token 的最长有效时间（秒），漏掉 revoke 时的自过期兜底。
    public static let shortLivedTTLSeconds: TimeInterval = 900

    private struct ShortLivedEntry: Sendable {
        let context: CallerContext
        let invocationID: String
        let expiresAt: ContinuousClock.Instant
    }

    private var ingressTokens: Set<String> = []
    /// 短期 token 附带签发过期时间；调用进入终态时仍由 `revoke(invocationID:)` 提前移除。
    private var shortLived: [String: ShortLivedEntry] = [:]
    private var tokenByInvocation: [String: String] = [:]
    /// 本进程内短期 token 审计记录（只保存在内存，用于设置页展示与验票）。
    private var auditRecords: [String: TokenAuditRecord] = [:]
    private let shortLivedTTL: TimeInterval

    /// 创建空的凭据仓库；初始不含任何外部或短期 token。
    /// - Parameter shortLivedTTL: 短期 token 有效秒数；默认 `shortLivedTTLSeconds`。
    public init(shortLivedTTL: TimeInterval = TokenVault.shortLivedTTLSeconds) {
        self.shortLivedTTL = max(0, shortLivedTTL)
    }

    // MARK: - 随机 token

    /// 生成随机 token（默认 32 字节，base64url 无填充）；`byteCount` 小于 1 时按 1 字节生成，避免空 token。
    public static func generateToken(byteCount: Int = 32) -> String {
        let count = max(1, byteCount)
        var generator = SystemRandomNumberGenerator()
        var bytes = [UInt8]()
        bytes.reserveCapacity(count)
        for _ in 0..<count {
            bytes.append(UInt8.random(in: 0...255, using: &generator))
        }
        return base64URL(bytes)
    }

    /// 将原始字节编码为无填充的 base64url 字符串。
    /// - Parameter bytes: 待编码的字节序列。
    /// - Returns: 使用 `-`/`_` 替代 `+`/`/` 且去除了 `=` 填充的编码结果。
    static func base64URL(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - 静态外部 token

    /// 新增静态外部 token；首尾空白会被去除，空串忽略。
    /// - Parameter token: 外部入口共享的原始 token。
    public func addIngressToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        ingressTokens.insert(trimmed)
    }

    // MARK: - 短期 token

    /// 为一次调用生成新的短期 token；同一调用重新生成时旧 token 立即失效。
    @discardableResult
    public func mintShortLived(invocationID: String, agentID: String, path: [String]) -> String {
        pruneExpiredShortLived()
        if let old = tokenByInvocation.removeValue(forKey: invocationID) {
            shortLived.removeValue(forKey: old)
        }
        let token = Self.generateToken()
        let context = CallerContext(
            source: .agent(agentID),
            parentInvocationID: invocationID,
            path: path
        )
        shortLived[token] = ShortLivedEntry(
            context: context,
            invocationID: invocationID,
            expiresAt: ContinuousClock.now.advanced(by: .seconds(shortLivedTTL))
        )
        tokenByInvocation[invocationID] = token
        // 使用稳定的 invocationID 作为审计记录 id：同一调用重铸时覆盖旧记录，而不是留下幽灵 active 行。
        auditRecords[invocationID] = TokenAuditRecord(
            id: invocationID,
            token: token,
            agentID: agentID,
            path: path,
            invocationID: invocationID,
            createdAt: Date()
        )
        return token
    }

    /// 调用进入终态时撤销其短期 token。
    public func revoke(invocationID: String) {
        if let token = tokenByInvocation.removeValue(forKey: invocationID) {
            shortLived.removeValue(forKey: token)
        }
        if var record = auditRecords[invocationID], record.revokedAt == nil {
            record.revokedAt = Date()
            auditRecords[invocationID] = record
        }
    }

    /// 撤销全部短期 token（保留审计记录并标记撤销时间），供关闭/重启时清空凭证。
    public func revokeAll() {
        shortLived.removeAll()
        tokenByInvocation.removeAll()
        let now = Date()
        for (id, var record) in Array(auditRecords) where record.revokedAt == nil {
            record.revokedAt = now
            auditRecords[id] = record
        }
    }

    /// 移除已过期短期 token 并标记对应审计记录撤销。
    private func expire(shortLivedToken token: String) {
        guard let entry = shortLived.removeValue(forKey: token) else { return }
        let invocationID = entry.invocationID
        if tokenByInvocation[invocationID] == token {
            tokenByInvocation.removeValue(forKey: invocationID)
        }
        if var record = auditRecords[invocationID], record.revokedAt == nil {
            record.revokedAt = Date()
            auditRecords[invocationID] = record
        }
    }

    /// 惰性清理全部已过期短期 token。
    private func pruneExpiredShortLived() {
        let now = ContinuousClock.now
        let expired = shortLived.filter { now >= $0.value.expiresAt }.map(\.key)
        for token in expired {
            expire(shortLivedToken: token)
        }
    }

    // MARK: - 审计查询

    /// 按调用 id 查询本进程内的 token 审计记录（含已撤销记录）；不存在返回 nil。
    /// - Parameter invocationID: 调用的唯一标识。
    public func auditRecord(invocationID: String) -> TokenAuditRecord? {
        pruneExpiredShortLived()
        return auditRecords[invocationID]
    }

    /// 返回全部审计记录：active 记录在前，其余按创建时间倒序排列。
    public func allAuditRecords() -> [TokenAuditRecord] {
        pruneExpiredShortLived()
        return auditRecords.values.sorted { lhs, rhs in
            if lhs.isActive != rhs.isActive { return lhs.isActive }
            return lhs.createdAt > rhs.createdAt
        }
    }

    /// 审计上限：优先淘汰最老的已撤销记录，保留所有 active 与最近历史；返回被淘汰的记录 id。
    public func enforceAuditLimit(_ limit: Int = TokenVaultDefaults.auditLimit) -> [String] {
        pruneExpiredShortLived()
        guard auditRecords.count > limit else { return [] }
        let ordered = auditRecords.values.sorted { $0.createdAt < $1.createdAt }
        var removed: [String] = []
        var remaining = auditRecords.count
        for record in ordered where remaining > limit {
            guard !record.isActive else { continue }
            auditRecords.removeValue(forKey: record.id)
            removed.append(record.id)
            remaining -= 1
        }
        return removed
    }

    /// 只读查询：该调用是否仍持有有效短期 token（测试用）。
    public func hasToken(forInvocationID invocationID: String) -> Bool {
        pruneExpiredShortLived()
        return tokenByInvocation[invocationID] != nil
    }

    /// 按原始 token 值解析调用者上下文；缺失或无效返回 nil。
    /// 已撤销的 token 即使旧 MCP 会话仍在，也会在这里返回 nil。
    public func resolveToken(_ token: String) -> CallerContext? {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if ingressTokens.contains(trimmed) {
            return .external
        }
        guard let entry = shortLived[trimmed] else { return nil }
        guard ContinuousClock.now < entry.expiresAt else {
            expire(shortLivedToken: trimmed)
            return nil
        }
        return entry.context
    }
}
