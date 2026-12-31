import Foundation

/// Agent 通过 ACP `configOptions`（session/new 或 session/set_config_option）上报的单个可选模型。
public struct ModelInfo: Codable, Sendable, Equatable, Hashable, Identifiable {
    /// 模型 id，作为选择值传给 ACP。
    public var id: String
    /// 展示名称；构造时若 `name` 为空则回退为 `id`。
    public var name: String
    /// 模型简介；未提供时为 nil。
    public var description: String?
    /// 上下文窗口上限；未提供时为 nil。
    public var contextLimit: Int?

    /// 创建模型信息；`name` 缺失或仅空白时使用 `id` 作为显示名。
    public init(id: String, name: String? = nil, description: String? = nil, contextLimit: Int? = nil) {
        self.id = id
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = trimmed.isEmpty ? id : trimmed
        self.description = description
        self.contextLimit = contextLimit
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, description, contextLimit
    }

    /// 反序列化模型信息：`name` 缺失或仅空白时同样回退为 `id`，保持显示名不变量。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            name: try container.decodeIfPresent(String.self, forKey: .name),
            description: try container.decodeIfPresent(String.self, forKey: .description),
            contextLimit: try container.decodeIfPresent(Int.self, forKey: .contextLimit)
        )
    }
}

/// 从 ACP `initialize` / `session/new` 观测到的 Agent 运行时信息（用于 Agents 页展示）。
public struct AgentObservedInfo: Codable, Sendable, Equatable {
    /// Agent 是否声明支持 HTTP MCP；未观测到为 nil。
    public var supportsHTTPMCP: Bool?
    /// 是否支持图片输入提示；未观测到为 nil。
    public var promptImage: Bool?
    /// 是否支持嵌入式上下文；未观测到为 nil。
    public var embeddedContext: Bool?
    /// 是否支持 `session/load`；未观测到为 nil。
    public var loadSession: Bool?
    /// ACP 协议版本号；未观测到为 nil。
    public var protocolVersion: Int?
    /// Agent 自报名称；未观测到为 nil。
    public var agentName: String?
    /// Agent 自报版本；未观测到为 nil。
    public var agentVersion: String?
    /// 当前模型 id；未观测到时为 nil。
    public var currentModel: String?
    /// 可用模型 id 列表；未观测到时为 nil。
    public var models: [String]?
    /// `configOptions` 里模型项的完整选项（含显示名与简介），供调用弹窗与检查器展示。
    public var modelOptions: [ModelInfo]?
    /// 可用模式 id 列表；未观测到时为 nil。
    public var modes: [String]?
    /// 可用模式选项（含展示名），供审批模式选择器展示；未观测到时为 nil。
    public var modeOptions: [ApprovalModeOption]?
    /// 当前模式 id；未观测到时为 nil。
    public var currentMode: String?
    /// 本记录最近更新时间。
    public var updatedAt: Date

    /// 创建观测信息；所有能力字段默认为 nil，`updatedAt` 默认为当前时间。
    public init(
        supportsHTTPMCP: Bool? = nil,
        promptImage: Bool? = nil,
        embeddedContext: Bool? = nil,
        loadSession: Bool? = nil,
        protocolVersion: Int? = nil,
        agentName: String? = nil,
        agentVersion: String? = nil,
        currentModel: String? = nil,
        models: [String]? = nil,
        modelOptions: [ModelInfo]? = nil,
        modes: [String]? = nil,
        modeOptions: [ApprovalModeOption]? = nil,
        currentMode: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.supportsHTTPMCP = supportsHTTPMCP
        self.promptImage = promptImage
        self.embeddedContext = embeddedContext
        self.loadSession = loadSession
        self.protocolVersion = protocolVersion
        self.agentName = agentName
        self.agentVersion = agentVersion
        self.currentModel = currentModel
        self.models = models
        self.modelOptions = modelOptions
        self.modes = modes
        self.modeOptions = modeOptions
        self.currentMode = currentMode
        self.updatedAt = updatedAt
    }

    /// 合入另一次观测：`other` 至少含一个观测字段且 `updatedAt` 不早于当前记录时，
    /// 其非 nil 字段覆盖当前值并采用 `other.updatedAt`；否则原样返回，避免陈旧观测倒退覆盖。
    public func merging(_ other: AgentObservedInfo) -> AgentObservedInfo {
        guard other.hasObservedFields, !hasObservedFields || other.updatedAt >= updatedAt else { return self }
        var copy = self
        if let value = other.supportsHTTPMCP { copy.supportsHTTPMCP = value }
        if let value = other.promptImage { copy.promptImage = value }
        if let value = other.embeddedContext { copy.embeddedContext = value }
        if let value = other.loadSession { copy.loadSession = value }
        if let value = other.protocolVersion { copy.protocolVersion = value }
        if let value = other.agentName { copy.agentName = value }
        if let value = other.agentVersion { copy.agentVersion = value }
        if let value = other.currentModel { copy.currentModel = value }
        if let value = other.models { copy.models = value }
        if let value = other.modelOptions { copy.modelOptions = value }
        if let value = other.modes { copy.modes = value }
        if let value = other.modeOptions { copy.modeOptions = value }
        if let value = other.currentMode { copy.currentMode = value }
        copy.updatedAt = other.updatedAt
        return copy
    }

    /// 是否至少有一个能力字段被观测到。
    private var hasObservedFields: Bool {
        supportsHTTPMCP != nil || promptImage != nil || embeddedContext != nil
            || loadSession != nil || protocolVersion != nil || agentName != nil
            || agentVersion != nil || currentModel != nil || models != nil
            || modelOptions != nil || modes != nil || modeOptions != nil || currentMode != nil
    }
}
