import Foundation

/// 单次调用的完整快照。终态调用由 `InvocationCoordinator` 保留。
public struct InvocationSnapshot: Codable, Sendable, Equatable, Identifiable {
    /// 本次调用的唯一 id（小写 UUID）。
    public var id: String
    /// 调用链根调用的 id；根调用自身即 `id`，外部 MCP 调用也为根。
    public var rootID: String
    /// 父调用 id；根调用为 nil。
    public var parentID: String?
    /// 发起调用的 Agent id；外部 MCP 客户端发起时为 nil。
    public var callerAgentID: String?
    /// 被调用目标 Agent 的配置 id。
    public var targetAgentID: String
    /// 含目标在内的调用链，如 `[A]`、`[A, B]`；长度上限由 `GatewayLimits.maxDepth` 决定（默认 4）。
    public var path: [String]
    /// 解析后的绝对工作目录，传给目标 Agent 会话。
    public var cwd: String
    /// 调用方提交的原始提示文本。
    public var prompt: String
    /// 本次调用使用的模型 id：显式选择值为选择值，否则为 Agent 在 ACP 握手/会话中上报的当前模型。
    public var model: String?
    /// 模型是否由调用方显式选择 / 切换（`session/set_config_option`），用于检查器展示「调用方切换」。
    public var modelExplicit: Bool = false
    /// 当前状态；只按 `InvocationStateMachine` 允许的路径迁移。
    public private(set) var state: InvocationState
    /// 已累积的输出文本（可能已按 `GatewayLimits.maxOutputCharacters` 截断）。
    public var output: String
    /// ACP `session/prompt` 返回的 stopReason；未完成时为 nil，终态兜底可能为网关合成的 `end_turn`。
    public var stopReason: String?
    /// 失败/取消时的结构化错误；成功或进行中为 nil。
    public var error: GatewayError?
    /// 调用创建时间。
    public var createdAt: Date
    /// 快照最近一次更新时间。
    public var updatedAt: Date
    /// 进入终态的时间；未结束恒为 nil，终态必有值（构造时缺失回退 `updatedAt`）。
    public var finishedAt: Date?

    /// 创建初始快照；默认状态为 `.starting`、输出为空、无结束时间。
    public init(
        id: String,
        rootID: String,
        parentID: String? = nil,
        callerAgentID: String? = nil,
        targetAgentID: String,
        path: [String],
        cwd: String,
        prompt: String,
        model: String? = nil,
        modelExplicit: Bool = false,
        state: InvocationState = .starting,
        output: String = "",
        stopReason: String? = nil,
        error: GatewayError? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        finishedAt: Date? = nil
    ) {
        self.id = id
        self.rootID = rootID
        self.parentID = parentID
        self.callerAgentID = callerAgentID
        self.targetAgentID = targetAgentID
        self.path = path
        self.cwd = cwd
        self.prompt = prompt
        self.model = model
        self.modelExplicit = modelExplicit
        self.state = state
        self.output = output
        self.stopReason = stopReason
        self.error = error
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        // 维持“终态 ⇔ 有结束时间”不变量：非终态忽略传入值，终态缺失时回退 updatedAt。
        self.finishedAt = state.isTerminal ? (finishedAt ?? updatedAt) : nil
    }

    /// 将快照状态与已执行迁移的状态机同步，并更新 `updatedAt`；首次进入终态时记录 `finishedAt`。
    /// - Parameter machine: 刚刚完成合法迁移的状态机。
    public mutating func synchronizeState(from machine: InvocationStateMachine) {
        state = machine.state
        let now = Date()
        updatedAt = now
        if state.isTerminal, finishedAt == nil {
            finishedAt = now
        }
    }

    /// 是否已进入终态（完成/失败/取消）。
    public var isTerminal: Bool { state.isTerminal }
}

/// `InvokeAgent` 成功调用的返回值；`stopReason` 通常为 ACP v1 `session/prompt` 返回值（缺失时由网关回退）。
public struct AgentCallResult: Sendable, Equatable {
    /// 成功完成的调用快照 id。
    public var invocationID: String
    /// 最终合并后的输出文本；可能已按 `GatewayLimits.maxOutputCharacters` 截断并附带截断标记。
    public var text: String
    /// ACP v1 `session/prompt` 的 stopReason；Agent 未返回时网关回退为 `end_turn`。
    public var stopReason: String

    /// 创建成功调用结果。
    public init(invocationID: String, text: String, stopReason: String) {
        self.invocationID = invocationID
        self.text = text
        self.stopReason = stopReason
    }
}
