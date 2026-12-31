import Foundation

/// 用户登记的本机 ACP Agent 配置（`agents.json` 的数组元素）。
public struct AgentConfig: Codable, Sendable, Equatable, Hashable, Identifiable {
    /// 小写 UUID，创建时生成，不可变。
    public let id: String
    /// 展示名称。
    public var name: String
    /// 启动 Agent 进程的可执行命令（或路径）。
    public var command: String
    /// 传给 Agent 进程的命令行参数。
    public var arguments: [String]
    /// 追加到 Agent 进程环境的键值对；空字典表示不额外注入。
    public var environment: [String: String]
    /// 是否启用该 Agent；停用后网关拒绝以 `AGENT_DISABLED` 调用它。
    public var enabled: Bool
    /// 常用 Agent 图标 id（对应 AgentIconCatalog）；nil 使用默认通用图标。
    public var icon: String?
    /// 若该 Agent 来自联网资源库安装，记录资源 id（如 `acp-claude`）；手动登记为 nil。
    public var libraryId: String?
    /// 新调用默认使用的审批模式；调用方可用单次调用的选择覆盖。
    public var approvalMode: ApprovalMode

    /// 创建 Agent 配置；默认启用并生成新的小写 UUID 作为 `id`。
    public init(
        id: String = AgentConfig.newID(),
        name: String,
        command: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        enabled: Bool = true,
        icon: String? = nil,
        libraryId: String? = nil,
        approvalMode: ApprovalMode = .manual
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.arguments = arguments
        self.environment = environment
        self.enabled = enabled
        self.icon = icon
        self.libraryId = libraryId
        self.approvalMode = approvalMode
    }

    /// JSON 编解码字段键；解码时 `arguments`/`environment`/`enabled` 缺失使用默认值。
    private enum CodingKeys: String, CodingKey {
        case id, name, command, arguments, environment, enabled, icon, libraryId, approvalMode
    }

    /// 容错解码：仅 `id`/`name`/`command` 必填，其余字段缺失时回退默认值。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.command = try container.decode(String.self, forKey: .command)
        self.arguments = try container.decodeIfPresent([String].self, forKey: .arguments) ?? []
        self.environment = try container.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.icon = try container.decodeIfPresent(String.self, forKey: .icon)
        self.libraryId = try container.decodeIfPresent(String.self, forKey: .libraryId)
        // 容错解码：非法 approvalMode 回退手动审批，避免单个字段错误导致整个 agents.json 被判损坏。
        self.approvalMode = (try? container.decode(ApprovalMode.self, forKey: .approvalMode)) ?? .manual
    }

    /// 生成小写 UUID 字符串。
    public static func newID() -> String {
        UUID().uuidString.lowercased()
    }

    /// 校验 `id` 是否为小写形式的合法 UUID（用于拒绝大小写混用或非法格式）。
    public static func isValidID(_ id: String) -> Bool {
        id == id.lowercased() && UUID(uuidString: id) != nil
    }
}
