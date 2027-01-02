import Foundation
import PolyGateDomain

/// 检查器侧栏的分页标签。
public enum InspectorTab: String, CaseIterable, Identifiable, Sendable {
    /// 会话概览页。
    case session
    /// 时间线页。
    case timeline
    /// 原始协议帧页。
    case protocolFrames
    /// 上下文用量页。
    case context

    /// 以原始值作为稳定标识。
    public var id: String { rawValue }

    /// 经本地化翻译后的分页标题。
    public var title: String {
        switch self {
        case .session: return PGI18n.t("session")
        case .timeline: return PGI18n.t("timeline")
        case .protocolFrames: return PGI18n.t("protocol")
        case .context: return PGI18n.t("context")
        }
    }
}

/// 管道页的视图呈现方式。
public enum PipelineViewMode: String, CaseIterable, Identifiable, Sendable {
    /// 拓扑图视图。
    case topo
    /// 管道图视图：按调用链分组展示调用方 → PolyGate → 目标 Agent。
    case graph
    /// 调用列表视图。
    case list

    /// 以原始值作为稳定标识。
    public var id: String { rawValue }

    /// 经本地化翻译后的视图标题。
    public var title: String {
        switch self {
        case .topo: return PGI18n.t("topology")
        case .graph: return PGI18n.t("pipeline")
        case .list: return PGI18n.t("call_list")
        }
    }
}

/// 调用列表的状态筛选条件。
public enum InvocationFilter: String, CaseIterable, Identifiable, Sendable {
    /// 不过滤，显示全部调用。
    case all
    /// 任一步骤仍在进行中的调用。
    case active
    /// 正在等待用户授权（`.waitingForPermission`）的调用。
    case waiting
    /// 已完成的调用。
    case completed
    /// 失败或被取消的调用。
    case failed

    /// 以原始值作为稳定标识。
    public var id: String { rawValue }

    /// 经本地化翻译后的筛选标题。
    public var title: String {
        switch self {
        case .all: return PGI18n.t("all")
        case .active: return PGI18n.t("active_3")
        case .waiting: return PGI18n.t("waiting")
        case .completed: return PGI18n.t("completed")
        case .failed: return PGI18n.t("failed_cancelled")
        }
    }

    /// 判断给定调用状态是否符合当前筛选条件。
    public func matches(_ state: InvocationState) -> Bool {
        switch self {
        case .all: return true
        case .active: return state.isActive
        case .waiting: return state == .waitingForPermission
        case .completed: return state == .completed
        case .failed: return state == .failed || state == .cancelled
        }
    }
}

/// 「发起调用」弹窗中真实的调用来源：外部 MCP 客户端，或某个已有调用的叶节点。
public enum InvokeCaller: Equatable, Sendable, Hashable {
    /// 来自外部 MCP 客户端。
    case external
    /// 来自已有调用的叶节点，关联值为父调用 id。
    case parentInvocation(String)
}

/// 「发起调用」弹窗中尚未提交的草稿表单。
public struct InvokeDraft: Identifiable, Equatable, Sendable {
    /// 草稿行的稳定标识；重放时由 `replayCopy()` 重新生成。
    public var id: UUID
    /// 目标 Agent 的标识。
    public var targetAgentID: String
    /// 显式选择的模型 id；`nil` 表示使用默认模型。
    public var modelId: String?
    /// 本次调用的审批模式覆盖；`nil` 表示沿用目标 Agent 配置的审批模式。
    public var approvalMode: ApprovalMode?
    /// 调用来源。
    public var caller: InvokeCaller
    /// 用户输入的提示词。
    public var prompt: String
    /// 工作目录；空字符串表示沿用目标 Agent 默认目录。
    public var cwd: String
    /// 最近一次预检结果；尚未预检时为 `nil`。
    public var precheck: InvokePrecheckReport?

    /// 创建草稿，默认生成新标识并以空提示词、空工作目录、外部调用方起稿。
    public init(
        id: UUID = UUID(),
        targetAgentID: String,
        modelId: String? = nil,
        approvalMode: ApprovalMode? = nil,
        caller: InvokeCaller = .external,
        prompt: String = "",
        cwd: String = "",
        precheck: InvokePrecheckReport? = nil
    ) {
        self.id = id
        self.targetAgentID = targetAgentID
        self.modelId = modelId
        self.approvalMode = approvalMode
        self.caller = caller
        self.prompt = prompt
        self.cwd = cwd
        self.precheck = precheck
    }

    /// 复制草稿用于重放：保留全部输入内容、生成新标识并清空预检结果。
    public func replayCopy() -> InvokeDraft {
        var copy = self
        copy.id = UUID()
        copy.precheck = nil
        return copy
    }
}

/// 预检被拒后保留在管道页顶部的记录（可回放弹窗）。
public struct PrecheckReject: Identifiable, Equatable, Sendable {
    /// 记录本身的稳定标识。
    public let id: UUID
    /// 预检拒绝的错误码。
    public var code: GatewayErrorCode
    /// 预检返回的错误消息文本。
    public var message: String
    /// 预检被拒的时间。
    public var timestamp: Date
    /// 可用于回放弹窗的原始草稿。
    public var draft: InvokeDraft

    /// 创建一条预检拒绝记录，默认生成新标识并取当前时间。
    public init(
        id: UUID = UUID(),
        code: GatewayErrorCode,
        message: String,
        timestamp: Date = Date(),
        draft: InvokeDraft
    ) {
        self.id = id
        self.code = code
        self.message = message
        self.timestamp = timestamp
        self.draft = draft
    }
}

/// 网关鉴权探测的结果。
public struct AuthProbeResult: Equatable, Sendable {
    /// HTTP 状态码；未收到响应时为 `nil`。
    public var statusCode: Int?
    /// 响应体原始文本。
    public var body: String
    /// 面向用户的补充说明。
    public var note: String

    /// 创建探测结果。
    public init(statusCode: Int?, body: String, note: String) {
        self.statusCode = statusCode
        self.body = body
        self.note = note
    }

    /// 仅在状态码为 200 或 202 时视为鉴权通过。
    public var isOK: Bool { statusCode == 200 || statusCode == 202 }
}

/// 轻提示（Toast）的语义样式。
public enum ToastKind: String, Sendable {
    /// 普通信息提示。
    case info
    /// 操作成功提示。
    case success
    /// 等待类提示。
    case waiting
    /// 警告提示。
    case warning
    /// 错误提示。
    case error
}

/// 一条待展示的轻提示状态。
public struct ToastState: Identifiable, Equatable, Sendable {
    /// 每次创建时自动生成的消息标识。
    public let id = UUID()
    /// 提示正文。
    public var text: String
    /// 提示的语义样式。
    public var kind: ToastKind

    /// 创建提示，默认使用 `.info` 样式。
    public init(text: String, kind: ToastKind = .info) {
        self.text = text
        self.kind = kind
    }
}

/// 调用历史页的状态筛选条件。
public enum HistoryStateFilter: String, CaseIterable, Identifiable, Sendable {
    /// 全部终态记录。
    case all
    /// 仅成功完成。
    case completed
    /// 仅失败。
    case failed
    /// 仅取消。
    case cancelled

    /// 以原始值作为稳定标识。
    public var id: String { rawValue }

    /// 经本地化翻译后的筛选标题。
    public var title: String {
        switch self {
        case .all: return PGI18n.t("all")
        case .completed: return PGI18n.t("completed")
        case .failed: return PGI18n.t("failed")
        case .cancelled: return PGI18n.t("cancelled")
        }
    }
}

/// 每个 Agent 的累计调用统计（Agents 页展示）。
public struct AgentRunStats: Equatable, Sendable {
    /// 累计调用次数（含成功与失败）。
    public var calls: Int = 0
    /// 成功完成次数。
    public var successes: Int = 0
    /// 失败或取消次数。
    public var failures: Int = 0
    /// 所有调用累计耗时（秒）。
    public var totalSeconds: Double = 0
    /// 最近一次错误的描述；无错误时为 `nil`。
    public var lastError: String?

    /// 创建零计数统计。
    public init() {}

    /// 成功率百分比（0–100）；无调用时为 0。
    public var successRate: Double {
        guard calls > 0 else { return 0 }
        return Double(successes) / Double(calls) * 100
    }

    /// 平均每次调用耗时（秒）；无调用时为 0。
    public var averageSeconds: Double {
        guard calls > 0 else { return 0 }
        return totalSeconds / Double(calls)
    }
}

/// 模型选择解析结果（对应原型 `PG.resolveModelChoice`）。
public struct ModelChoice: Equatable, Sendable {
    /// 解析是否成功。
    public var ok: Bool
    /// 最终选中的模型；解析失败时为 `nil`。
    public var model: ModelInfo?
    /// 目标 Agent 的默认模型 id。
    public var defaultId: String
    /// 最终选中项是否为默认模型。
    public var isDefault: Bool
    /// 可选的模型列表。
    public var options: [ModelInfo]
    /// 请求中指定的模型 id。
    public var requested: String

    /// 创建模型选择解析结果。
    public init(
        ok: Bool,
        model: ModelInfo?,
        defaultId: String,
        isDefault: Bool,
        options: [ModelInfo],
        requested: String
    ) {
        self.ok = ok
        self.model = model
        self.defaultId = defaultId
        self.isDefault = isDefault
        self.options = options
        self.requested = requested
    }
}

/// 发起调用弹窗的调用方选择项（供 Picker 使用）。
public struct InvokeCallerChoice: Identifiable, Hashable, Sendable {
    /// 选项的唯一标识。
    public let id: String
    /// 选项的展示标题。
    public let title: String
    /// 对应的真实调用来源。
    public let caller: InvokeCaller
    /// 调用来源的层级路径文本，用于辅助说明。
    public let pathText: String

    /// 创建调用方选择项。
    public init(id: String, title: String, caller: InvokeCaller, pathText: String) {
        self.id = id
        self.title = title
        self.caller = caller
        self.pathText = pathText
    }
}
