import Foundation

/// 会话流里的条目类型（与原型「会话」页对应）。
public enum SessionItemKind: String, Codable, Sendable, Equatable {
    /// 用户提交的提示。
    case userPrompt
    /// Agent 的思考片段。
    case thought
    /// Agent 的回复文本。
    case message
    /// 工具调用/结果条目。
    case tool
    /// 计划条目。
    case plan
    /// 权限请求/解决条目。
    case permission
    /// 会话通知。
    case notice
    case sessionMessage
}

/// 工具调用涉及的文件位置。
public struct ToolLocation: Codable, Sendable, Equatable, Hashable {
    /// 文件路径。
    public var path: String
    /// 行号（从 1 开始）；未指定时为 nil。
    public var line: Int?

    /// 创建文件位置。
    public init(path: String, line: Int? = nil) {
        self.path = path
        self.line = line
    }
}

/// 工具调用在 UI 中展示所需的全部字段（跨 `tool_call` / `tool_call_update` 合并）。
public struct ToolCallDetail: Codable, Sendable, Equatable {
    /// 工具调用 id；跨更新合并的键。
    public var id: String
    /// 工具名称；未上报时为 nil。
    public var name: String?
    /// 展示标题；合并时非空才覆盖。
    public var title: String
    /// 工具类型（如 read/edit/execute）。
    public var kind: String?
    /// ACP 工具调用状态。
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
    /// 工具涉及的文件位置列表；无位置时为空数组。
    public var locations: [ToolLocation]

    /// 创建工具调用详情；`locations` 默认为空数组。
    public init(
        id: String,
        name: String? = nil,
        title: String,
        kind: String? = nil,
        status: String? = nil,
        rawInput: String? = nil,
        rawOutput: String? = nil,
        contentText: String? = nil,
        diffPath: String? = nil,
        diffOld: String? = nil,
        diffNew: String? = nil,
        locations: [ToolLocation] = []
    ) {
        self.id = id
        self.name = name
        self.title = title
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

    /// 局部更新：nil 或空字符串的文本/路径字段保留旧值；`diffOld`/`diffNew` 允许为空串（空文件内容有意义）。
    public func merging(
        name: String?,
        title: String?,
        kind: String?,
        status: String?,
        rawInput: String?,
        rawOutput: String?,
        contentText: String?,
        diffPath: String?,
        diffOld: String?,
        diffNew: String?,
        locations: [ToolLocation]?
    ) -> ToolCallDetail {
        var copy = self
        if let name, !name.isEmpty { copy.name = name }
        if let title, !title.isEmpty { copy.title = title }
        if let kind, !kind.isEmpty { copy.kind = kind }
        if let status, !status.isEmpty { copy.status = status }
        if let rawInput, !rawInput.isEmpty { copy.rawInput = rawInput }
        if let rawOutput, !rawOutput.isEmpty { copy.rawOutput = rawOutput }
        if let contentText, !contentText.isEmpty { copy.contentText = contentText }
        if let diffPath, !diffPath.isEmpty { copy.diffPath = diffPath }
        if let diffOld { copy.diffOld = diffOld }
        if let diffNew { copy.diffNew = diffNew }
        if let locations { copy.locations = locations }
        return copy
    }
}

/// ACP `plan` 更新里的单条计划。
public struct PlanStepInfo: Codable, Sendable, Equatable {
    /// 计划步骤的可读描述。
    public var content: String
    /// 优先级（如 high/medium/low）；未提供时为 nil。
    public var priority: String?
    /// 步骤状态（如 pending/in_progress/completed）；未提供时为 nil。
    public var status: String?

    /// 创建计划步骤。
    public init(content: String, priority: String? = nil, status: String? = nil) {
        self.content = content
        self.priority = priority
        self.status = status
    }
}

/// 会话流中的单个条目；同 id 的后续更新表示 upsert。
public struct SessionItem: Codable, Sendable, Equatable, Identifiable {
    /// 会话条目 id；同 id 后续更新按 upsert 覆盖。
    public var id: String
    /// 所属调用 id。
    public var invocationID: String
    /// 条目类型。
    public var kind: SessionItemKind
    /// 条目生成时间。
    public var timestamp: Date
    /// 主展示文本（消息内容、工具标题或通知标题等）。
    public var text: String
    /// 所属 assistant 消息 id，用于分片分组；无分组时为 nil。
    public var messageID: String?
    /// `kind == .tool` 时的工具调用详情。
    public var tool: ToolCallDetail?
    /// `kind == .plan` 时的计划步骤列表。
    public var planSteps: [PlanStepInfo]?
    /// `kind == .permission` 时关联的权限请求 id。
    public var permissionID: String?
    /// 权限解决结果；未解决时为 nil。
    public var permissionResolution: PermissionResolution?
    /// `kind == .notice` 时的通知严重级别。
    public var noticeSeverity: String?
    /// `kind == .notice` 时的通知详情；无详情时为 nil。
    public var noticeDetail: String?
    /// 所属会话；nil 表示根会话转录，非 nil 表示子会话 id。
    public let sessionID: String?
    /// `kind == .sessionMessage` 时的消息元数据。
    public let sessionMessage: SessionMessageMetadata?

    /// 创建会话条目；其余字段按类型按需填充，默认空文本、当前时间。
    public init(
        id: String,
        invocationID: String,
        kind: SessionItemKind,
        timestamp: Date = Date(),
        text: String = "",
        messageID: String? = nil,
        tool: ToolCallDetail? = nil,
        planSteps: [PlanStepInfo]? = nil,
        permissionID: String? = nil,
        permissionResolution: PermissionResolution? = nil,
        noticeSeverity: String? = nil,
        noticeDetail: String? = nil,
        sessionID: String? = nil,
        sessionMessage: SessionMessageMetadata? = nil
    ) {
        self.id = id
        self.invocationID = invocationID
        self.kind = kind
        self.timestamp = timestamp
        self.text = text
        self.messageID = messageID
        self.tool = tool
        self.planSteps = planSteps
        self.permissionID = permissionID
        self.permissionResolution = permissionResolution
        self.noticeSeverity = noticeSeverity
        self.noticeDetail = noticeDetail
        self.sessionID = sessionID
        self.sessionMessage = sessionMessage
    }
}
