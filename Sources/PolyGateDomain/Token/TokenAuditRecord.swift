import Foundation

/// TokenVault 的审计记录：只用于本机设置页展示与验票，不持久化到磁盘。
public struct TokenAuditRecord: Codable, Sendable, Equatable, Identifiable {
    /// 显式相等性：覆盖全部实际值字段（含 `token`），确保同一 id 重铸新令牌时变化检测能识别，
    /// 且新增持久化字段时不会因手写清单遗漏而静默失效。
    public static func == (lhs: TokenAuditRecord, rhs: TokenAuditRecord) -> Bool {
        lhs.id == rhs.id
            && lhs.token == rhs.token
            && lhs.agentID == rhs.agentID
            && lhs.path == rhs.path
            && lhs.invocationID == rhs.invocationID
            && lhs.createdAt == rhs.createdAt
            && lhs.revokedAt == rhs.revokedAt
    }
    /// 审计记录 id；实际等于 `invocationID`（同一调用重铸令牌时覆盖旧记录）。
    public var id: String
    /// 短期 bearer 令牌明文，仅保留在内存中；不写入编码输出，反序列化时置为空串。
    public var token: String
    /// 令牌签发给哪个 Agent。
    public var agentID: String
    /// 签发时的调用链祖先列表。
    public var path: [String]
    /// 关联的调用 id。
    public var invocationID: String
    /// 令牌铸造时间。
    public var createdAt: Date
    /// 令牌撤销时间；仍有效时为 nil。
    public var revokedAt: Date?

    /// 创建审计记录；默认当前时间且未撤销。
    public init(
        id: String,
        token: String,
        agentID: String,
        path: [String],
        invocationID: String,
        createdAt: Date = Date(),
        revokedAt: Date? = nil
    ) {
        self.id = id
        self.token = token
        self.agentID = agentID
        self.path = path
        self.invocationID = invocationID
        self.createdAt = createdAt
        self.revokedAt = revokedAt
    }

    /// 令牌是否仍有效（尚未撤销）。
    public var isActive: Bool { revokedAt == nil }

    /// 内存中是否保留可用的 bearer 凭证；反序列化得到的记录为 false。
    /// 验票前应据此拒绝发送空 `Authorization: Bearer` 请求。
    public var hasTokenInMemory: Bool { !token.isEmpty }

    private enum CodingKeys: String, CodingKey {
        case id, agentID, path, invocationID, createdAt, revokedAt
    }

    /// 反序列化审计记录：不恢复 `token`（置为空串），其余字段按编码字段读取。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        // token 只在内存中保留，反序列化得到的记录不恢复 bearer 凭证。
        self.token = ""
        self.agentID = try container.decode(String.self, forKey: .agentID)
        self.path = try container.decode([String].self, forKey: .path)
        self.invocationID = try container.decode(String.self, forKey: .invocationID)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.revokedAt = try container.decodeIfPresent(Date.self, forKey: .revokedAt)
    }

    /// 编码审计记录：故意不输出 `token` 字段，避免凭证落盘。
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(agentID, forKey: .agentID)
        try container.encode(path, forKey: .path)
        try container.encode(invocationID, forKey: .invocationID)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(revokedAt, forKey: .revokedAt)
    }

}

/// 审计记录的文本描述扩展：输出遮蔽后的令牌，避免日志泄露完整凭证。
extension TokenAuditRecord: CustomStringConvertible, CustomDebugStringConvertible {
    /// 调试描述：包含遮蔽后的令牌与归属信息，不泄露完整令牌。
    public var description: String {
        "TokenAuditRecord(id: \(id), token: \(maskedToken), agentID: \(agentID), invocationID: \(invocationID))"
    }

    /// 调试描述，与 `description` 相同。
    public var debugDescription: String { description }

    /// 遮蔽令牌：仅当长度足够（> 16）时保留前 4 位与后 4 位，否则全部遮蔽，避免短令牌泄露大部分字符。
    private var maskedToken: String {
        guard token.count > 16 else { return "••••••••" }
        return "\(token.prefix(4))…\(token.suffix(4))"
    }
}
