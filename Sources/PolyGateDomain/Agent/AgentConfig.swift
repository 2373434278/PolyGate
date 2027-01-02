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
    /// 绑定托管插件时记录插件 id；绑定后启动由托管 Bun 解析，绝不回退宿主命令。
    public var pluginID: String?

    /// 绑定插件时登记 `command` 使用的非可执行哨兵前缀，防止缺解析器时误启动宿主命令。
    public static let pluginCommandSentinelPrefix = "polygate-plugin:"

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
        approvalMode: ApprovalMode = .manual,
        pluginID: String? = nil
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
        self.pluginID = pluginID
    }

    /// 绑定插件时应写入的非可执行哨兵命令。
    /// - Parameter pluginID: 插件 id。
    /// - Returns: `polygate-plugin:<pluginID>`。
    public static func pluginCommandSentinel(for pluginID: String) -> String {
        "\(pluginCommandSentinelPrefix)\(pluginID)"
    }

    /// JSON 编解码字段键；解码时 `arguments`/`environment`/`enabled` 缺失使用默认值。
    private enum CodingKeys: String, CodingKey {
        case id, name, command, arguments, environment, enabled, icon, libraryId, approvalMode, pluginID
    }

    /// 容错解码：仅 `id`/`name`/`command` 必填，其余字段缺失时回退默认值。
    /// 除 `approvalMode`/`pluginID` 外的字段类型错误仍视为文件损坏；`approvalMode` 非法回退 `.manual`，
    /// `pluginID` 非法时视为未绑定并清空哨兵命令，保持绑定表示一致。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        let decodedCommand = try container.decode(String.self, forKey: .command)
        self.arguments = try container.decodeIfPresent([String].self, forKey: .arguments) ?? []
        self.environment = try container.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.icon = try container.decodeIfPresent(String.self, forKey: .icon)
        self.libraryId = try container.decodeIfPresent(String.self, forKey: .libraryId)
        // 容错解码：非法 approvalMode 回退手动审批，避免单个字段错误导致整个 agents.json 被判损坏。
        self.approvalMode = (try? container.decode(ApprovalMode.self, forKey: .approvalMode)) ?? .manual
        // 容错解码：非法 pluginID 视为未绑定，避免单个字段错误导致整个 agents.json 被判损坏。
        let decodedPluginID = (try? container.decodeIfPresent(String.self, forKey: .pluginID)) ?? nil
        if decodedPluginID == nil, decodedCommand.hasPrefix(AgentConfig.pluginCommandSentinelPrefix) {
            // 绑定状态只允许存在完整两种表示：丢弃 pluginID 时同步清空哨兵命令，
            // 避免把 `polygate-plugin:<id>` 当宿主可执行文件启动，也避免 UI 仍将其视为插件 Agent。
            self.command = ""
            self.pluginID = nil
        } else {
            self.command = decodedCommand
            self.pluginID = decodedPluginID
        }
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
