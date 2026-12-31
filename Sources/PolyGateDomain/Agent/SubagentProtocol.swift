import Foundation

/// 子代理声明的取消能力。
public struct SubagentCapabilities: Sendable, Equatable {
    public let canCancel: Bool

    public init(canCancel: Bool) {
        self.canCancel = canCancel
    }
}

/// 子代理空闲状态携带的错误信息。
public struct SubagentError: Sendable, Equatable {
    public let code: Int
    public let message: String

    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }
}

/// 子代理上报的生命周期状态。
public enum SubagentState: Sendable, Equatable {
    case running
    case requiresAction
    case idle(stopReason: String?, error: SubagentError?)
    /// 协议上报告为 `"unknown"`：状态不可观测。
    case unobservable
    /// 无法识别的状态；`raw` 为紧凑 JSON 原文。
    case other(state: String, raw: String?)
}

/// 可区分「未提供 / 清除 / 设值」的字段 patch。
public enum SubagentPatch<Value: Sendable & Equatable>: Sendable, Equatable {
    case unchanged
    case clear
    case set(Value)
}

/// `subagent_update` 的字段级 patch。
public struct SubagentUpdatePatch: Sendable, Equatable {
    public let title: SubagentPatch<String>
    public let description: SubagentPatch<String>
    public let capabilities: SubagentPatch<SubagentCapabilities>
    public let state: SubagentPatch<SubagentState>
    public let cwd: SubagentPatch<String>
    public let additionalDirectories: SubagentPatch<[String]>

    public init(
        title: SubagentPatch<String> = .unchanged,
        description: SubagentPatch<String> = .unchanged,
        capabilities: SubagentPatch<SubagentCapabilities> = .unchanged,
        state: SubagentPatch<SubagentState> = .unchanged,
        cwd: SubagentPatch<String> = .unchanged,
        additionalDirectories: SubagentPatch<[String]> = .unchanged
    ) {
        self.title = title
        self.description = description
        self.capabilities = capabilities
        self.state = state
        self.cwd = cwd
        self.additionalDirectories = additionalDirectories
    }
}

/// 归一化后的 `subagent_update` 事件。
public struct SubagentUpdateEvent: Sendable, Equatable {
    /// 子会话 id（`subagent_update` 内的 `sessionId`）。
    public let sessionID: String
    /// 外层 `session/update` 的会话 id；缺省时为根会话。
    public let parentSessionID: String
    public let patch: SubagentUpdatePatch

    public init(sessionID: String, parentSessionID: String, patch: SubagentUpdatePatch) {
        self.sessionID = sessionID
        self.parentSessionID = parentSessionID
        self.patch = patch
    }
}

/// 子代理会话的运行时记录。
public struct SubagentSessionRecord: Sendable, Equatable, Identifiable {
    /// 子会话 id。
    public let id: String
    /// 所属调用 id。
    public let invocationID: String
    /// 直接父会话 id；创建后不可变。
    public let parentSessionID: String
    public var title: String?
    public var description: String?
    public var capabilities: SubagentCapabilities?
    /// `nil` 表示从未上报或已清除：状态未确认。
    public var state: SubagentState?
    public var cwd: String?
    public var additionalDirectories: [String]?
    public var contextUsage: ContextUsageSnapshot?
    public var updatedAt: Date

    public init(
        id: String,
        invocationID: String,
        parentSessionID: String,
        title: String? = nil,
        description: String? = nil,
        capabilities: SubagentCapabilities? = nil,
        state: SubagentState? = nil,
        cwd: String? = nil,
        additionalDirectories: [String]? = nil,
        contextUsage: ContextUsageSnapshot? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.invocationID = invocationID
        self.parentSessionID = parentSessionID
        self.title = title
        self.description = description
        self.capabilities = capabilities
        self.state = state
        self.cwd = cwd
        self.additionalDirectories = additionalDirectories
        self.contextUsage = contextUsage
        self.updatedAt = updatedAt
    }
}

/// 会话消息内容块的可显示表示。
public struct SessionMessageBlock: Sendable, Equatable {
    /// `"text"` / `"image"` / `"audio"` / `"resource_link"` / `"resource"` / `"unknown"` 等。
    public let type: String
    /// 可显示文本或占位标记。
    public let text: String

    public init(type: String, text: String) {
        self.type = type
        self.text = text
    }
}

/// 会话消息内容更新语义。
public enum SessionMessageContentUpdate: Sendable, Equatable {
    case unchanged
    /// 整体替换；`replace([])` 表示 null 或 [] 清空。
    case replace([SessionMessageBlock])
    /// chunk 追加快照。
    case append([SessionMessageBlock])
}

/// 归一化后的 `session_message` / `session_message_chunk` 更新。
public struct SessionMessageUpdate: Sendable, Equatable {
    public let messageID: String
    public let senderSessionID: SubagentPatch<String>
    public let recipientSessionID: SubagentPatch<String>
    public let senderMessageID: SubagentPatch<String>
    public let recipientMessageID: SubagentPatch<String>
    public let content: SessionMessageContentUpdate

    public init(
        messageID: String,
        senderSessionID: SubagentPatch<String> = .unchanged,
        recipientSessionID: SubagentPatch<String> = .unchanged,
        senderMessageID: SubagentPatch<String> = .unchanged,
        recipientMessageID: SubagentPatch<String> = .unchanged,
        content: SessionMessageContentUpdate = .unchanged
    ) {
        self.messageID = messageID
        self.senderSessionID = senderSessionID
        self.recipientSessionID = recipientSessionID
        self.senderMessageID = senderMessageID
        self.recipientMessageID = recipientMessageID
        self.content = content
    }
}

/// 会话消息在 SessionItem 上展示的元数据快照。
public struct SessionMessageMetadata: Codable, Sendable, Equatable {
    public let messageID: String
    public let senderSessionID: String?
    public let recipientSessionID: String?
    public let senderMessageID: String?
    public let recipientMessageID: String?

    public init(
        messageID: String,
        senderSessionID: String? = nil,
        recipientSessionID: String? = nil,
        senderMessageID: String? = nil,
        recipientMessageID: String? = nil
    ) {
        self.messageID = messageID
        self.senderSessionID = senderSessionID
        self.recipientSessionID = recipientSessionID
        self.senderMessageID = senderMessageID
        self.recipientMessageID = recipientMessageID
    }
}

/// 子会话内部更新的归一化载荷。
public enum SubagentChildUpdate: Sendable, Equatable {
    case messageChunk(messageID: String?, text: String)
    case thoughtChunk(messageID: String?, text: String)
    case toolCallDetail(id: String, update: ToolCallUpdatePayload)
    case planEntries([PlanStepInfo])
    case contextUsage(used: Int, size: Int, model: String?, costAmount: Double?, currency: String?)
    case notice(severity: String, title: String, detail: String?)
    case sessionMessage(SessionMessageUpdate)
    case state(SubagentPatch<SubagentState>)
    case unknown(kind: String, summary: String)
}
