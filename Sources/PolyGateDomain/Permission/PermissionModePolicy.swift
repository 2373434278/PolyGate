/// 已知 ACP Agent 的手动权限审批模式策略：Agent 标识 → 期望 configId / 模式 id / 是否支持。
public struct PermissionModePolicy: Sendable, Equatable {
    /// 期望的 ACP 配置项 id；解析 `configOptions` 时按该 id 精确选取。
    public let configID: String?
    /// 期望的模式 id；切换请求与响应校验均以该 id 为准。
    public let modeID: String?
    /// 是否由 PolyGate 在 prompt 前强制切换到该模式；不支持的 Agent 保持原有调用行为。
    public let isSupported: Bool
    /// 手动审批模式要求的最低 Agent 版本（语义化版本）；缺失或低于该版本时按不支持处理。
    public let minimumAgentVersion: String?

    public init(
        configID: String?,
        modeID: String?,
        isSupported: Bool,
        minimumAgentVersion: String? = nil
    ) {
        self.configID = configID
        self.modeID = modeID
        self.isSupported = isSupported
        self.minimumAgentVersion = minimumAgentVersion
    }

    /// 是否需要强制切换手动审批模式。
    public var requiresManualApprovalMode: Bool {
        isSupported && !(modeID ?? "").isEmpty
    }

    /// 每 Agent 的策略表：键为资源 id / 规范化 Agent 标识。
    public static let table: [String: PermissionModePolicy] = [
        // Claude Code：mode=default 是 Manual（每次改动前询问）。
        "acp-claude": PermissionModePolicy(configID: "mode", modeID: "default", isSupported: true),
        // Gemini CLI：mode 选项的 default 是 Prompts for approval。
        "acp-gemini": PermissionModePolicy(configID: "mode", modeID: "default", isSupported: true),
        // Goose ACP 服务端：mode=approve 表示每次工具调用前询问（default 仅用于 Goose 作为客户端映射外部 provider）。
        "acp-goose": PermissionModePolicy(configID: "mode", modeID: "approve", isSupported: true),
        // Codex ACP：read-only 要求编辑文件与联网均先请求用户审批（workspace-write 会直接放行工作区编辑）。
        // 1.7.0–1.13.1 的 read-only 实际仍按 workspace-write 沙箱运行（GHSA-q7r6-hpr8-86cj），必须使用 >= 2.0.0。
        "acp-codex": PermissionModePolicy(
            configID: "mode",
            modeID: "read-only",
            isSupported: true,
            minimumAgentVersion: "2.0.0"
        ),
        // Cursor Agent：没有手动审批 mode；工具调用默认走 request_permission。
        "acp-cursor": PermissionModePolicy(configID: "mode", modeID: nil, isSupported: false),
        // Amp：权限项 id 为 permission，但 default 不保证逐次审批，不标记为手动模式。
        "acp-amp": PermissionModePolicy(configID: "permission", modeID: nil, isSupported: false),
        // Qwen Code：mode=default 表示每次工具调用前询问。
        "acp-qwen": PermissionModePolicy(configID: "mode", modeID: "default", isSupported: true),
        // OpenCode：mode 是主 Agent（build/plan），不是审批级别。
        "acp-opencode": PermissionModePolicy(configID: nil, modeID: nil, isSupported: false),
        // Cline：plan/act 是工作流模式，不是审批级别。
        "acp-cline": PermissionModePolicy(configID: nil, modeID: nil, isSupported: false),
        // OpenCodeReview：代码评审型 Agent，没有审批模式。
        "acp-opencodereview": PermissionModePolicy(configID: nil, modeID: nil, isSupported: false),
        // Kimi Code：模式是工作流预设，不保证逐次人工审批，保持 Agent 默认模式。
        "acp-kimi": PermissionModePolicy(configID: nil, modeID: nil, isSupported: false),
        // Kilo：模式是工作流预设，不保证逐次人工审批，保持 Agent 默认模式。
        "acp-kilo": PermissionModePolicy(configID: nil, modeID: nil, isSupported: false),
        // Mistral Vibe：模式是工作流预设，不保证逐次人工审批，保持 Agent 默认模式。
        "acp-mistral-vibe": PermissionModePolicy(configID: nil, modeID: nil, isSupported: false),
        // Pi：模式是工作流预设，不保证逐次人工审批，保持 Agent 默认模式。
        "acp-pi": PermissionModePolicy(configID: nil, modeID: nil, isSupported: false),
        // DeepAgents：模式是工作流预设，不保证逐次人工审批，保持 Agent 默认模式。
        "acp-deepagents": PermissionModePolicy(configID: nil, modeID: nil, isSupported: false),
        // Crush：模式是工作流预设，不保证逐次人工审批，保持 Agent 默认模式。
        "acp-crush": PermissionModePolicy(configID: nil, modeID: nil, isSupported: false),
        // Codewhale：未公布逐次人工审批模式，保持 Agent 默认模式。
        "acp-codewhale": PermissionModePolicy(configID: nil, modeID: nil, isSupported: false),
        // Hermes：未公布逐次人工审批模式，保持 Agent 默认模式。
        "acp-hermes": PermissionModePolicy(configID: nil, modeID: nil, isSupported: false),
    ]

    /// 可执行文件/参数别名 → 策略标识，用于无 `libraryId` 的自定义配置识别。
    private static let aliases: [(identifier: String, names: [String])] = [
        ("acp-claude", ["claude-agent-acp", "claude-code-acp"]),
        ("acp-codex", ["codex-acp"]),
        ("acp-cursor", ["cursor-agent"]),
        ("acp-gemini", ["gemini", "@google/gemini-cli"]),
        ("acp-opencode", ["opencode", "opencode-ai"]),
        ("acp-goose", ["goose"]),
        ("acp-cline", ["cline"]),
        ("acp-amp", ["amp-acp"]),
        ("acp-qwen", ["qwen", "qwen-code", "@qwen-code/qwen-code"]),
        ("acp-opencodereview", ["ocr-acp"]),
        ("acp-kimi", ["kimi", "@moonshot-ai/kimi-code"]),
        ("acp-kilo", ["kilo", "kilocode", "@kilocode/cli"]),
        ("acp-mistral-vibe", ["vibe-acp", "mistral-vibe"]),
        ("acp-pi", ["pi-acp"]),
        ("acp-deepagents", ["deepagents-acp"]),
        ("acp-crush", ["crush"]),
        ("acp-codewhale", ["codewhale"]),
        ("acp-hermes", ["hermes-acp"]),
    ]

    /// 按 Agent 标识解析策略：优先 `libraryId` 精确匹配，其次可执行文件基名或包运行器的包名匹配。
    public static func policy(for agent: AgentConfig) -> PermissionModePolicy? {
        if let libraryId = agent.libraryId?.lowercased(), let policy = table[libraryId] {
            return policy
        }
        let identity = AgentCommandIdentity(command: agent.command, arguments: agent.arguments)
        for entry in aliases where identity.matches(aliases: entry.names) {
            if let policy = table[entry.identifier] {
                return policy
            }
        }
        return nil
    }
}
