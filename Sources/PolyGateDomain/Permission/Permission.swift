import Foundation

/// Agent 返回的权限选项，原样保留 `optionId` 与 `name`。
public struct PermissionOption: Codable, Sendable, Equatable, Hashable, Identifiable {
    /// Agent 提供的选项 id；解决时原样回传，禁止本地改写。
    public var optionId: String
    /// 选项的展示名称。
    public var name: String
    /// ACP 选项类型（如 allow_once/allow_always/reject_once）；Agent 未提供时为 nil。
    public var kind: String?

    /// `Identifiable` 视图 id，等于 `optionId`。
    public var id: String { optionId }

    /// 创建权限选项。
    public init(optionId: String, name: String, kind: String? = nil) {
        self.optionId = optionId
        self.name = name
        self.kind = kind
    }
}

/// 一次 `session/request_permission` 请求的 UI 视图模型。
public struct PermissionRequest: Codable, Sendable, Equatable, Identifiable {
    /// 本次权限请求的唯一 id。
    public var id: String
    /// 发起权限请求的调用 id。
    public var invocationID: String
    /// 需要授权的工具调用标题。
    public var toolCallTitle: String
    /// Agent 提供的可选解决选项；构造时按 `optionId` 去重并丢弃空 id（保持首次出现顺序）。
    /// 空列表表示 Agent 未提供任何可解决选项，调用方应拒绝此类请求而不是登记为待决。
    public var options: [PermissionOption]
    /// 发起请求的子会话 id；nil 表示根会话。
    public let sessionID: String?

    /// 创建权限请求视图模型；按 `optionId` 去重并丢弃空 id，保证 `Identifiable` 标识唯一且选项可精确回传。
    public init(
        id: String,
        invocationID: String,
        toolCallTitle: String,
        options: [PermissionOption],
        sessionID: String? = nil
    ) {
        self.id = id
        self.invocationID = invocationID
        self.toolCallTitle = toolCallTitle
        var seen = Set<String>()
        self.options = options.filter { option in
            guard !option.optionId.isEmpty else { return false }
            return seen.insert(option.optionId).inserted
        }
        self.sessionID = sessionID
    }

    private enum CodingKeys: String, CodingKey {
        case id, invocationID, toolCallTitle, options, sessionID
    }

    /// 反序列化权限请求：与 `init` 一样对 `options` 去重并丢弃空 id。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            invocationID: try container.decode(String.self, forKey: .invocationID),
            toolCallTitle: try container.decode(String.self, forKey: .toolCallTitle),
            options: try container.decode([PermissionOption].self, forKey: .options),
            sessionID: try container.decodeIfPresent(String.self, forKey: .sessionID)
        )
    }

    /// 为 Agent 提供的某个选项构造解决结果；选项不在请求列表中时返回 nil。
    public func resolution(for option: PermissionOption) -> PermissionResolution? {
        resolution(forOptionID: option.optionId)
    }

    /// 按 optionId 构造解决结果：仅接受非空且属于本请求 `options` 的原始 id。
    public func resolution(forOptionID optionId: String) -> PermissionResolution? {
        guard !optionId.isEmpty, options.contains(where: { $0.optionId == optionId }) else {
            return nil
        }
        return .selected(optionId)
    }
}

/// 用户对权限请求的解决结果；只回传精确的 optionId 或取消，不推测“始终允许”。
/// 从请求构造结果时优先使用 `PermissionRequest.resolution(for:)` / `resolution(forOptionID:)` 校验归属。
public enum PermissionResolution: Codable, Sendable, Equatable {
    /// 用户选择了某个选项；关联值为 Agent 原始 `optionId`（通过请求工厂可保证非空且属于提供选项）。
    case selected(String)
    /// 用户取消权限请求，不向 Agent 回传允许。
    case cancelled

    /// 面向纯文本导出的稳定（非本地化）展示文本；用户界面文案应由 UI 层按解决结果本地化。
    public var displayText: String {
        switch self {
        case .selected(let optionId):
            return "selected(\(optionId))"
        case .cancelled:
            return "cancelled"
        }
    }
}
