import Foundation

/// 固定错误码。UI 只按 code 选择中文文案，详细消息与 stderr 摘要放检查器。
public enum GatewayErrorCode: String, Codable, Sendable, Equatable, CaseIterable {
    /// 入口令牌或调用凭证无效/缺失。
    case unauthorized = "UNAUTHORIZED"
    /// 目标 Agent id 不存在。
    case agentNotFound = "AGENT_NOT_FOUND"
    /// 目标 Agent 已停用。
    case agentDisabled = "AGENT_DISABLED"
    /// 请求的模型不在目标 Agent 当前可用模型中。
    case modelUnavailable = "MODEL_UNAVAILABLE"
    /// 目标 Agent 不支持或无法切换到手动权限审批模式。
    case permissionModeUnavailable = "PERMISSION_MODE_UNAVAILABLE"
    /// Agent 试图调用自身。
    case selfCallRejected = "SELF_CALL_REJECTED"
    /// 调用链中出现重复 Agent 或形成环路。
    case recursionRejected = "RECURSION_REJECTED"
    /// 调用链深度超过 `GatewayLimits.maxDepth`。
    case depthExceeded = "DEPTH_EXCEEDED"
    /// 并发调用数已达 `GatewayLimits.maxConcurrent`。
    case busy = "BUSY"
    /// 工具参数缺失或格式非法。
    case invalidArgument = "INVALID_ARGUMENT"
    /// 工作目录不存在或不可用。
    case invalidCwd = "INVALID_CWD"
    /// prompt 字节数超过 `GatewayLimits.maxPromptBytes`。
    case promptTooLarge = "PROMPT_TOO_LARGE"
    /// 调用或权限等待超过对应超时限制。
    case timeout = "TIMEOUT"
    /// 调用被取消（用户取消或父调用取消）。
    case cancelled = "CANCELLED"
    /// 目标 Agent 进程意外退出。
    case targetExited = "TARGET_EXITED"
    /// ACP/JSON-RPC 协议错误或超长帧。
    case protocolError = "PROTOCOL_ERROR"
    /// Agent 返回错误或 `session/prompt` 以错误结束。
    case agentError = "AGENT_ERROR"

    /// MCP `CallToolResult` 的唯一文本格式：`<CODE>: <可读消息>`。
    public func mcpText(message: String) -> String {
        "\(rawValue): \(message)"
    }
}

/// 网关结构化错误：固定错误码 + 可读消息，可选携带目标进程 stderr 尾部供检查器展示。
public struct GatewayError: Error, Codable, Sendable, Equatable, LocalizedError, CustomStringConvertible {
    /// 稳定错误码；UI 据此选择中文文案。
    public var code: GatewayErrorCode
    /// 面向开发者/检查器的可读消息，不保证本地化。
    public var message: String
    /// 目标 Agent 进程 stderr 末尾的截取内容；无 stderr 时为 nil。
    public var stderrTail: String?

    /// 创建错误；默认不带 stderr 摘要。
    public init(code: GatewayErrorCode, message: String, stderrTail: String? = nil) {
        self.code = code
        self.message = message
        self.stderrTail = stderrTail
    }

    /// `LocalizedError` 描述，格式为 `<CODE>: <message>`。
    public var errorDescription: String? { "\(code.rawValue): \(message)" }

    /// 调试/日志描述，格式为 `<CODE>: <message>`。
    public var description: String { "\(code.rawValue): \(message)" }

    /// 给 MCP 工具结果与 UI 检查器使用的可读文本。
    public var mcpMessage: String { code.mcpText(message: message) }
}


