import Foundation

/// 主侧边栏页面枚举。
public enum SidebarPage: String, CaseIterable, Identifiable, Sendable {
    /// 实时管道页（调用拓扑与检查器）。
    case pipeline
    /// 调用历史页（本地持久化记录与累计使用统计）。
    case history
    /// 联网资源库页（Agent / MCP / 文档目录）。
    case library
    /// Agent 管理页。
    case agents
    /// 设置页。
    case settings

    /// `Identifiable` 标识使用原始值。
    public var id: String { rawValue }

    /// 侧边栏显示标题。
    public var title: String {
        switch self {
        case .pipeline: return PGI18n.t("live_pipeline")
        case .history: return PGI18n.t("call_history")
        case .library: return PGI18n.t("resource_library")
        case .agents: return PGI18n.t("agents")
        case .settings: return PGI18n.t("settings")
        }
    }

    /// 侧边栏使用的 SF Symbols 图标名。
    public var systemImage: String {
        switch self {
        case .pipeline: return "waveform.path.ecg"
        case .history: return "clock.arrow.circlepath"
        case .library: return "globe"
        case .agents: return "cpu"
        case .settings: return "gearshape"
        }
    }
}

/// 阻断横幅：配置或 agents 文件损坏时显示（不覆盖原文件，网关不启动）。
public struct FatalBanner: Equatable, Sendable {
    /// 损坏的文件名（展示给用户）。
    public var fileName: String
    /// 损坏原因说明。
    public var message: String
    /// 是否提供「恢复默认」操作（由 Composition Root 注入恢复流程）。
    public var canRecover: Bool

    /// 构造阻断横幅内容。
    public init(fileName: String, message: String, canRecover: Bool) {
        self.fileName = fileName
        self.message = message
        self.canRecover = canRecover
    }
}

/// Agent 增删改时的失败原因（用于表单校验与活动调用保护）。
public enum AgentEditError: Error, LocalizedError, Equatable, Sendable {
    /// 运行时尚未装配，无法执行变更。
    case notReady
    /// 该 Agent 存在活动调用，禁止修改启动命令或删除。
    case activeInvocation
    /// 表单参数校验失败，附带可读原因。
    case invalid(String)
    /// Agent 注册表持久化或条目状态失败，附带底层错误描述。
    case registry(String)

    /// 本地化错误描述，供 toast 直接展示。
    public var errorDescription: String? {
        switch self {
        case .notReady:
            return PGI18n.t("gateway_not_ready_yet")
        case .activeInvocation:
            return PGI18n.t("this_agent_has_active_calls_its_command_arguments_and_dele")
        case .invalid(let reason):
            return reason
        case .registry(let reason):
            return reason
        }
    }
}
