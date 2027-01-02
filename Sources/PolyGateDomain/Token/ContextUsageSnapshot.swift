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

    /// 创建上下文用量快照；`used`/`size` 负值归一为 0，`costAmount` 负值归一为 0、非有限数归一为 nil；
    /// 拒绝把 Agent 上报的非法数值原样带入快照、历史记录与界面。
    public init(
        used: Int,
        size: Int,
        model: String? = nil,
        costAmount: Double? = nil,
        currency: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.used = max(0, used)
        self.size = max(0, size)
        self.model = model
        self.costAmount = Self.normalizedCost(costAmount)
        self.currency = currency
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case used, size, model, costAmount, currency, updatedAt
    }

    /// 反序列化用量快照：经由 `init` 归一化负值与非法费用，使不变量对持久化数据同样成立。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            used: try container.decode(Int.self, forKey: .used),
            size: try container.decode(Int.self, forKey: .size),
            model: try container.decodeIfPresent(String.self, forKey: .model),
            costAmount: try container.decodeIfPresent(Double.self, forKey: .costAmount),
            currency: try container.decodeIfPresent(String.self, forKey: .currency),
            updatedAt: try container.decode(Date.self, forKey: .updatedAt)
        )
    }

    /// 归一化费用：非有限值视为未上报，负值钳制为 0。
    private static func normalizedCost(_ costAmount: Double?) -> Double? {
        guard let costAmount, costAmount.isFinite else { return nil }
        return max(0, costAmount)
    }

    /// 用量占比，范围 `0...1`；`size <= 0`（窗口未知）时返回 `nil`，超出上下限时钳制。
    public var fraction: Double? {
        guard size > 0 else { return nil }
        return min(max(Double(used) / Double(size), 0), 1)
    }
}
