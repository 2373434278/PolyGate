import Foundation

/// 时间线条目类型；UI 检查器据此选择样式。
public enum TimelineKind: String, Codable, Sendable, Equatable {
    /// 调用状态迁移/生命周期信息。
    case lifecycle
    /// 普通文本更新摘要。
    case update
    /// 工具调用相关条目。
    case toolCall
    /// 计划更新条目。
    case plan
    /// 权限请求与解决记录。
    case permission
    /// 错误信息。
    case error
    /// 子调用（Agent 嵌套调用）记录。
    case childCall
    /// 调用方在调用进行中切换模型（ACP `session/set_config_option`）。
    case model
}

/// 检查器时间线条目。
public struct TimelineEntry: Codable, Sendable, Equatable, Identifiable {
    /// 时间线条目唯一 id；默认使用小写 UUID。
    public var id: String
    /// 所属调用 id。
    public var invocationID: String
    /// 条目生成时间。
    public var timestamp: Date
    /// 条目类型，决定检查器样式。
    public var kind: TimelineKind
    /// 条目展示文本。
    public var text: String
    /// 文本是否由 PolyGate 模板生成、可交给 UI 本地化；默认 `false`，仅显式开启的模板进入翻译。
    public var isLocalizable: Bool

    /// 创建时间线条目；未显式传入时生成小写 UUID 与当前时间。
    /// `isLocalizable` 默认 `false`（失败关闭）：只有确认不含用户/第三方内容的 PolyGate 模板才显式设为 `true`。
    public init(
        id: String = UUID().uuidString.lowercased(),
        invocationID: String,
        timestamp: Date = Date(),
        kind: TimelineKind,
        text: String,
        isLocalizable: Bool = false
    ) {
        self.id = id
        self.invocationID = invocationID
        self.timestamp = timestamp
        self.kind = kind
        self.text = text
        self.isLocalizable = isLocalizable
    }
}

/// 网关运行状态。
public enum GatewayStatus: Sendable, Equatable, Codable {
    /// 网关正在监听指定端口。
    case running(port: Int)
    /// 网关已停止。
    case stopped
    /// 网关启动或运行失败，附带错误消息。
    case failed(message: String)
}

/// 事件载荷（Sendable 值类型）。
public enum PipelineEventPayload: Sendable, Equatable {
    /// 快照状态变化、终态、文本合并后的完整快照。
    case invocationUpdated(InvocationSnapshot)
    /// 流式文本增量（仅文本）；AppModel 可按 20 Hz 合并发布。
    case textDelta(invocationID: String, text: String)
    /// 检查器时间线追加。
    case timeline(TimelineEntry)
    /// 会话流条目 upsert（同 id 覆盖）。
    case sessionItem(SessionItem)
    /// 上下文用量更新。
    case contextUsage(invocationID: String, usage: ContextUsageSnapshot)
    /// 子代理会话记录创建或字段更新（同 id 覆盖）。
    case subagentUpdated(invocationID: String, subagent: SubagentSessionRecord)
    /// 检查器「协议」页的原始 JSON-RPC 帧。
    case protocolFrame(ProtocolFrame)
    /// 从 ACP 初始化/建会话观测到的 Agent 运行时能力。
    case agentObserved(agentID: String, info: AgentObservedInfo)
    /// 短期 token 铸造/撤销审计记录（同 id 覆盖）。
    case tokenAudit(TokenAuditRecord)
    /// TokenVault 审计上限淘汰的旧记录 id。
    case tokenAuditsPruned(ids: [String])
    /// 目标 Agent 发起授权请求。
    case permissionRequested(PermissionRequest)
    /// 权限已解决（选择或取消）。
    case permissionResolved(permissionID: String, invocationID: String, resolution: PermissionResolution)
    /// `clearFinished()` 删除了这些调用（根及其后代）。
    case cleared(invocationIDs: [String])
    /// 网关启动/停止/失败。
    case gatewayStatus(GatewayStatus)
}

/// EventBus 发布的带单调递增 sequence 的事件。
public struct PipelineEvent: Sendable, Equatable, Identifiable {
    /// EventBus 发布的单调递增序号，用作事件唯一标识。
    public var sequence: Int
    /// 事件发布时间。
    public var timestamp: Date
    /// 事件载荷。
    public var payload: PipelineEventPayload

    /// `Identifiable` id，等于 `sequence`。
    public var id: Int { sequence }

    /// 创建事件；默认使用当前时间。
    public init(sequence: Int, timestamp: Date = Date(), payload: PipelineEventPayload) {
        self.sequence = sequence
        self.timestamp = timestamp
        self.payload = payload
    }
}
