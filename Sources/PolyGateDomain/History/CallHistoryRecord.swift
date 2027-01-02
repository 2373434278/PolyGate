import Foundation

/// 一次进入终态的调用的持久化记录。
///
/// 仅包含可离线恢复的字段；提示词与输出沿用实时流水线的截断结果（输出上限为
/// `GatewayLimits.maxOutputCharacters`）。调用未进入终态时不会产生记录。
public struct CallHistoryRecord: Codable, Sendable, Equatable, Identifiable {
    /// 当前记录结构版本；解码时版本不一致的行会被存储实现跳过。
    ///
    /// 提升版本号会丢弃磁盘上全部旧记录，必须先提供迁移路径再提升。
    public static let currentSchemaVersion = 1

    /// 记录结构版本。
    public let schemaVersion: Int
    /// 调用 id（小写 UUID），与实时流水线快照一致。
    public let id: String
    /// 调用链根调用的 id。
    public let rootID: String
    /// 父调用 id；根调用为 nil。
    public let parentID: String?
    /// 发起调用的 Agent id；外部 MCP 客户端发起时为 nil。
    public let callerAgentID: String?
    /// 被调用目标 Agent 的配置 id。
    public let targetAgentID: String
    /// 调用结束时目标 Agent 的显示名称。
    public let targetAgentName: String
    /// 调用方提交的原始提示文本。
    public let prompt: String
    /// 调用累积的输出文本（已按上限截断）。
    public let output: String
    /// 调用终态。
    public let state: InvocationState
    /// 失败/取消时的结构化错误；成功为 nil。
    public let error: GatewayError?
    /// ACP `session/prompt` 返回的 stopReason；失败/取消时为 nil。
    public let stopReason: String?
    /// 本次调用使用的模型 id。
    public let model: String?
    /// 调用的创建时间。
    public let createdAt: Date
    /// 调用进入终态的时间。
    public let finishedAt: Date
    /// 从创建到进入终态的耗时（毫秒）。
    public let durationMilliseconds: Int
    /// 最后一次上报的上下文用量快照；会话未上报时为 nil。
    public let usage: ContextUsageSnapshot?

    /// 由终态调用快照构造记录。
    ///
    /// - Parameters:
    ///   - snapshot: 调用快照；必须已进入终态且带有 `finishedAt`。
    ///   - targetAgentName: 调用结束时目标 Agent 的显示名称。
    ///   - usage: 会话最近一次上报的上下文用量；未上报为 nil。
    /// - Returns: 快照未进入终态或缺少结束时间时返回 `nil`。
    public init?(
        snapshot: InvocationSnapshot,
        targetAgentName: String,
        usage: ContextUsageSnapshot?
    ) {
        guard snapshot.state.isTerminal, let finishedAt = snapshot.finishedAt else {
            return nil
        }
        let duration = max(0, finishedAt.timeIntervalSince(snapshot.createdAt))
        self.schemaVersion = Self.currentSchemaVersion
        self.id = snapshot.id
        self.rootID = snapshot.rootID
        self.parentID = snapshot.parentID
        self.callerAgentID = snapshot.callerAgentID
        self.targetAgentID = snapshot.targetAgentID
        self.targetAgentName = targetAgentName
        self.prompt = snapshot.prompt
        self.output = snapshot.output
        self.state = snapshot.state
        self.error = snapshot.error
        self.stopReason = snapshot.stopReason
        self.model = snapshot.model
        self.createdAt = snapshot.createdAt
        self.finishedAt = finishedAt
        let rawMilliseconds = (duration * 1000).rounded()
        let cappedMilliseconds = rawMilliseconds.isFinite
            ? min(rawMilliseconds, Double(Int.max / 2))
            : Double(Int.max / 2)
        self.durationMilliseconds = Int(cappedMilliseconds)
        self.usage = usage
    }

    /// JSON 编解码字段。
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, rootID, parentID, callerAgentID, targetAgentID, targetAgentName
        case prompt, output, state, error, stopReason, model, createdAt, finishedAt
        case durationMilliseconds, usage
    }

    /// 反序列化持久化记录：仅接受终态记录且耗时非负（时钟回拨导致 `finishedAt < createdAt` 时耗时已钳为 0，
    /// 允许往返）；否则抛错由存储跳过该行。避免语义损坏的历史行流入统计与界面。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let state = try container.decode(InvocationState.self, forKey: .state)
        guard state.isTerminal else {
            throw DecodingError.dataCorruptedError(
                forKey: .state,
                in: container,
                debugDescription: "调用历史记录必须为终态：\(state.rawValue)"
            )
        }
        let createdAt = try container.decode(Date.self, forKey: .createdAt)
        let finishedAt = try container.decode(Date.self, forKey: .finishedAt)
        let durationMilliseconds = try container.decode(Int.self, forKey: .durationMilliseconds)
        guard durationMilliseconds >= 0 else {
            throw DecodingError.dataCorruptedError(
                forKey: .durationMilliseconds,
                in: container,
                debugDescription: "调用历史记录的耗时不能为负：\(durationMilliseconds)"
            )
        }
        self.schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        self.id = try container.decode(String.self, forKey: .id)
        self.rootID = try container.decode(String.self, forKey: .rootID)
        self.parentID = try container.decodeIfPresent(String.self, forKey: .parentID)
        self.callerAgentID = try container.decodeIfPresent(String.self, forKey: .callerAgentID)
        self.targetAgentID = try container.decode(String.self, forKey: .targetAgentID)
        self.targetAgentName = try container.decode(String.self, forKey: .targetAgentName)
        self.prompt = try container.decode(String.self, forKey: .prompt)
        self.output = try container.decode(String.self, forKey: .output)
        self.state = state
        self.error = try container.decodeIfPresent(GatewayError.self, forKey: .error)
        self.stopReason = try container.decodeIfPresent(String.self, forKey: .stopReason)
        self.model = try container.decodeIfPresent(String.self, forKey: .model)
        self.createdAt = createdAt
        self.finishedAt = finishedAt
        self.durationMilliseconds = durationMilliseconds
        self.usage = try container.decodeIfPresent(ContextUsageSnapshot.self, forKey: .usage)
    }

    /// 返回仅替换 `prompt`、`output` 与 `error` 的记录副本。
    ///
    /// 其余字段（含 `schemaVersion`）与 `self` 保持一致。
    ///
    /// - Parameters:
    ///   - prompt: 新的提示文本。
    ///   - output: 新的输出文本。
    ///   - error: 新的结构化错误。
    /// - Returns: 替换内容后的记录。
    public func replacingContent(
        prompt: String,
        output: String,
        error: GatewayError?
    ) -> CallHistoryRecord {
        CallHistoryRecord(
            copying: self,
            prompt: prompt,
            output: output,
            error: error
        )
    }

    /// 复制已有记录并替换内容字段。
    private init(
        copying record: CallHistoryRecord,
        prompt: String,
        output: String,
        error: GatewayError?
    ) {
        self.schemaVersion = record.schemaVersion
        self.id = record.id
        self.rootID = record.rootID
        self.parentID = record.parentID
        self.callerAgentID = record.callerAgentID
        self.targetAgentID = record.targetAgentID
        self.targetAgentName = record.targetAgentName
        self.prompt = prompt
        self.output = output
        self.state = record.state
        self.error = error
        self.stopReason = record.stopReason
        self.model = record.model
        self.createdAt = record.createdAt
        self.finishedAt = record.finishedAt
        self.durationMilliseconds = record.durationMilliseconds
        self.usage = record.usage
    }
}
