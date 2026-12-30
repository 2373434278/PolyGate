import Foundation

/// ACP `usage_update` 归一化后的上下文用量快照。
public struct ContextUsageSnapshot: Codable, Sendable, Equatable {
    /// 已使用的上下文 token 数。
    public var used: Int
    /// 上下文窗口总 token 数；为 0 表示未知。
    public var size: Int
    /// 上报时的模型 id；未上报时为 nil。
    public var model: String?
    /// 本次会话累计费用；未上报时为 nil。
    public var costAmount: Double?
    /// 费用货币单位；未上报时为 nil。
    public var currency: String?
    /// 快照更新时间。
    public var updatedAt: Date

    /// 创建上下文用量快照；未传入时使用当前时间。
    public init(
        used: Int,
        size: Int,
        model: String? = nil,
        costAmount: Double? = nil,
        currency: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.used = used
        self.size = size
        self.model = model
        self.costAmount = costAmount
        self.currency = currency
        self.updatedAt = updatedAt
    }

    /// 用量占比，范围 `0...1`；`size <= 0` 时返回 0，超出上下限时钳制。
    public var fraction: Double {
        guard size > 0 else { return 0 }
        return min(max(Double(used) / Double(size), 0), 1)
    }
}
