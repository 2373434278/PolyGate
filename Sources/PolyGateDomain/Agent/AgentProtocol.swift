import Foundation

/// `AgentSession.initialize` 的返回能力子集。
public struct AgentCapabilities: Codable, Sendable, Equatable {
    /// ACP 协议版本号。
    public var protocolVersion: Int
    /// `agentCapabilities.mcpCapabilities.http`。
    public var supportsHTTPMCP: Bool

    /// 创建能力摘要。
    public init(protocolVersion: Int, supportsHTTPMCP: Bool) {
        self.protocolVersion = protocolVersion
        self.supportsHTTPMCP = supportsHTTPMCP
    }
}

/// 传入 ACP `session/new` 的 MCP server 描述。
///
/// 不声明 `Codable`：ACP v1 线格式由 `ACPAgentSession.newSession` 显式构造（`headers` 编码为
/// 排序后的 `[{name, value}]` 数组），默认合成编码出的字典形状与线格式不一致，禁止直接序列化。
public struct MCPServerConfig: Sendable, Equatable {
    /// 传输类型，默认 `"http"`。
    public var type: String
    /// 暴露给 Agent 的 MCP server 名称。
    public var name: String
    /// MCP server 地址（指向 PolyGate 自身的本地端点）。
    public var url: String
    /// 随请求发送的请求头（含短期 bearer 令牌等）；空字典表示无额外头。
    public var headers: [String: String]

    /// 创建 MCP server 描述；默认 `type` 为 `"http"`、无额外请求头。
    public init(type: String = "http", name: String, url: String, headers: [String: String] = [:]) {
        self.type = type
        self.name = name
        self.url = url
        self.headers = headers
    }
}

/// ACP v1 `session/prompt` 的响应：保留原始 stopReason。
public struct PromptOutcome: Codable, Sendable, Equatable {
    /// ACP 原始 stopReason 字符串，不做枚举映射。
    public var stopReason: String

    /// 创建 prompt 结果。
    public init(stopReason: String) {
        self.stopReason = stopReason
    }
}

/// 从 ACP `session/update` 归一化出的更新摘要。
public enum AgentUpdate: Sendable, Equatable {
    /// 文本增量（同时进入快照 output 与流式事件）。
    case textDelta(String)
    /// 带 messageId 的 assistant 消息分片（只用于会话流条目分组）。
    case messageChunk(messageID: String?, text: String)
    /// thinking 分片（只用于会话流条目）。
    case thoughtChunk(messageID: String?, text: String)
    /// `tool_call` / `tool_call_update` 的完整字段。
    case toolCallDetail(id: String, update: ToolCallUpdatePayload)
    /// `plan` 全量条目。
    case planEntries([PlanStepInfo])
    /// `usage_update` 上下文用量。
    case contextUsage(used: Int, size: Int, model: String?, costAmount: Double?, currency: String?)
    /// 从 `initialize` / `session/new` 观测到的 Agent 运行时能力。
    case observed(AgentObservedInfo)
    /// `notice` 会话提示。
    case notice(severity: String, title: String, detail: String?)
    /// 未识别的更新类型，保留原始 `kind` 与摘要文本。
    case unknown(kind: String, summary: String)
    /// 根会话转录中的 `session_message` / `session_message_chunk` 更新。
    case sessionMessage(SessionMessageUpdate)
}

/// `tool_call` / `tool_call_update` 解析后的原始载荷（字段为 nil 表示本次更新未提供）。
public struct ToolCallUpdatePayload: Sendable, Equatable {
    /// 工具调用展示标题。
    public var title: String?
    /// 工具名称。
    public var name: String?
    /// 工具类型（如 read/edit/execute）。
    public var kind: String?
    /// ACP 工具调用状态（如 pending/in_progress/completed/failed）。
    public var status: String?
    /// 原始输入参数文本。
    public var rawInput: String?
    /// 原始输出文本。
    public var rawOutput: String?
    /// 归一化后的内容文本。
    public var contentText: String?
    /// 文件差异的目标路径。
    public var diffPath: String?
    /// 文件差异的旧内容。
    public var diffOld: String?
    /// 文件差异的新内容。
    public var diffNew: String?
    /// 工具涉及的文件位置列表。
    public var locations: [ToolLocation]?

    /// 创建部分更新载荷；未提供的字段保持 nil（合并时保留旧值）。
    public init(
        title: String? = nil,
        name: String? = nil,
        kind: String? = nil,
        status: String? = nil,
        rawInput: String? = nil,
        rawOutput: String? = nil,
        contentText: String? = nil,
        diffPath: String? = nil,
        diffOld: String? = nil,
        diffNew: String? = nil,
        locations: [ToolLocation]? = nil
    ) {
        self.title = title
        self.name = name
        self.kind = kind
        self.status = status
        self.rawInput = rawInput
        self.rawOutput = rawOutput
        self.contentText = contentText
        self.diffPath = diffPath
        self.diffOld = diffOld
        self.diffNew = diffNew
        self.locations = locations
    }
}

/// 单个 ACP 会话事件流里的元素。
public enum AgentSessionEvent: Sendable, Equatable {
    /// 归一化后的会话更新。
    case update(AgentUpdate)
    /// 子代理声明或字段 patch。
    case subagentUpdate(SubagentUpdateEvent)
    /// 已声明子代理的子会话更新。
    case childUpdate(sessionID: String, update: SubagentChildUpdate)
    /// Agent 发起权限请求。
    case permissionRequested(PermissionRequest)
    /// 需要记录到检查器的原始协议帧。
    case protocolFrame(ProtocolFrame)
}
