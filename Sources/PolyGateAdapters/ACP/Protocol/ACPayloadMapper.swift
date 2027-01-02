import ACPModel
import Foundation
import PolyGateDomain

/// ACP `session/update` 载荷到领域类型的纯映射函数。
enum ACPPayloadMapper {
    /// 从工具内容中提取的首个 diff 片段。
    struct ParsedDiff: Equatable {
        let path: String
        let oldText: String?
        let newText: String
    }

    /// 工具调用内容解析结果：聚合的文本与首个 diff。
    struct ParsedContent: Equatable {
        var text: String?
        var diff: ParsedDiff?
    }

    // MARK: - JSON 压缩与截断

    /// 将 `JsonValue` 转为适合展示/作为 raw 保存的紧凑文本。
    /// 对象按键排序；字符串直接返回内容；非有限浮点数按 JSON 规范输出为 `null`；
    /// 结果按字段上限截断并追加既有省略标记。编码失败时同样回退为 `null`。
    static func compactJSON(_ value: JsonValue, limit: Int = 128 * 1024) -> String {
        let raw: String
        switch value {
        case .string(let string):
            raw = string
        case .bool(let bool):
            raw = bool ? "true" : "false"
        case .int(let int):
            raw = String(int)
        case .double(let double):
            if !double.isFinite {
                raw = "null"
            } else if double == double.rounded(.towardZero), abs(double) < 1e15 {
                raw = String(Int64(double))
            } else {
                raw = String(double)
            }
        case .null:
            raw = "null"
        case .array, .object:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            if let data = try? encoder.encode(Self.jsonSafe(value)),
               let text = String(data: data, encoding: .utf8) {
                raw = text
            } else {
                raw = "null"
            }
        }
        return truncateField(raw, limit: limit)
    }

    /// 递归把非有限浮点数替换为 JSON `null`，避免非有限值让 `JSONEncoder` 抛错。
    private static func jsonSafe(_ value: JsonValue) -> JsonValue {
        switch value {
        case .double(let double):
            return double.isFinite ? value : .null
        case .array(let elements):
            return .array(elements.map(jsonSafe))
        case .object(let fields):
            return .object(fields.mapValues(jsonSafe))
        case .string, .bool, .int, .null:
            return value
        }
    }

    /// 可选版本：`nil` 与 JSON `null` 返回 `nil`。
    static func compactJSON(_ value: JsonValue?) -> String? {
        guard let value, !value.isNull else { return nil }
        return compactJSON(value, limit: 128 * 1024)
    }

    /// 单条工具/协议字段上限，避免大行在事件历史与 UI 中成倍复制。
    static func truncateField(_ text: String, limit: Int = 128 * 1024) -> String {
        ProtocolFramePayload.truncate(text, limit: limit) {
            "\n…[truncated field: \($0) bytes total]"
        }
    }

    // MARK: - subagent_update / state_update

    /// 解析 `subagent_update` 顶层字段 patch：键缺失保持、null 清除、值整体替换。
    /// 非法类型抛 `ACPCodecError("subagent_update 字段非法")`。
    static func mapSubagentUpdatePatch(_ update: [String: JsonValue]) throws -> SubagentUpdatePatch {
        SubagentUpdatePatch(
            title: try stringPatch(update, "title"),
            description: try stringPatch(update, "description"),
            capabilities: try capabilitiesPatch(update),
            state: try statePatch(update),
            cwd: try stringPatch(update, "cwd"),
            additionalDirectories: try stringArrayPatch(update, "additionalDirectories")
        )
    }

    private static func stringPatch(_ object: [String: JsonValue], _ key: String) throws -> SubagentPatch<String> {
        guard let raw = object[key] else { return .unchanged }
        if raw.isNull { return .clear }
        guard let value = raw.stringValue else {
            throw ACPCodecError("subagent_update 字段非法")
        }
        return .set(truncateField(value))
    }

    private static func stringArrayPatch(
        _ object: [String: JsonValue],
        _ key: String
    ) throws -> SubagentPatch<[String]> {
        guard let raw = object[key] else { return .unchanged }
        if raw.isNull { return .clear }
        guard let array = raw.arrayValue else {
            throw ACPCodecError("subagent_update 字段非法")
        }
        var result: [String] = []
        for element in array {
            guard let value = element.stringValue else {
                throw ACPCodecError("subagent_update 字段非法")
            }
            result.append(value)
        }
        return .set(result)
    }

    private static func capabilitiesPatch(
        _ object: [String: JsonValue]
    ) throws -> SubagentPatch<PolyGateDomain.SubagentCapabilities> {
        guard let raw = object["capabilities"] else { return .unchanged }
        if raw.isNull { return .clear }
        guard let capabilities = raw.objectValue else {
            throw ACPCodecError("subagent_update 字段非法")
        }
        guard let cancel = capabilities["cancel"] else {
            return .set(SubagentCapabilities(canCancel: false))
        }
        if cancel.isNull {
            return .set(SubagentCapabilities(canCancel: false))
        }
        guard cancel.objectValue != nil else {
            throw ACPCodecError("subagent_update 字段非法")
        }
        return .set(PolyGateDomain.SubagentCapabilities(canCancel: true))
    }

    private static func statePatch(
        _ object: [String: JsonValue]
    ) throws -> SubagentPatch<SubagentState> {
        guard let raw = object["state"] else { return .unchanged }
        if raw.isNull { return .clear }
        return .set(mapState(raw))
    }

    /// 容错映射子代理状态：未知字符串/对象/非对象统一落入 `.other`，不抛错。
    static func mapState(_ raw: JsonValue) -> SubagentState {
        guard let object = raw.objectValue,
              let state = object["state"]?.stringValue else {
            return .other(state: "unknown", raw: compactJSON(raw))
        }
        switch state {
        case "running":
            return .running
        case "requires_action":
            return .requiresAction
        case "unknown":
            return .unobservable
        case "idle":
            let stopReason = object["stopReason"]?.stringValue
            var error: SubagentError?
            if let errorObject = object["error"]?.objectValue,
               let code = errorObject["code"]?.intValue {
                // 只有 code 而缺少 message 时保留错误并回退为紧凑 JSON 文本，避免丢失失败原因。
                let message = errorObject["message"]?.stringValue
                    ?? compactJSON(.object(errorObject))
                error = SubagentError(code: code, message: truncateField(message))
            }
            return .idle(stopReason: stopReason, error: error)
        default:
            return .other(state: state, raw: compactJSON(raw))
        }
    }

    /// 解析顶层 `state_update` 的 `state` 字段：缺失违规、null 清除、其他按状态映射。
    static func mapStateUpdate(_ update: [String: JsonValue]) throws -> SubagentPatch<SubagentState> {
        guard let raw = update["state"] else {
            throw ACPCodecError("state_update 缺少 state")
        }
        if raw.isNull { return .clear }
        // 兼容扁平 `{"state":"running"}` 与嵌套 `{"state":{"state":"running"}}` 两种载荷。
        if raw.stringValue != nil {
            return .set(mapState(.object(update)))
        }
        return .set(mapState(raw))
    }

    // MARK: - session_message / session_message_chunk

    static func mapSessionMessage(_ update: [String: JsonValue]) throws -> SessionMessageUpdate {
        guard let messageID = update["messageId"]?.stringValue, !messageID.isEmpty else {
            throw ACPCodecError("session_message 缺少 messageId")
        }
        let content: SessionMessageContentUpdate
        if let rawContent = update["content"] {
            if rawContent.isNull {
                content = .replace([])
            } else if let array = rawContent.arrayValue {
                content = .replace(mapBlocks(array))
            } else {
                throw ACPCodecError("session_message content 非法")
            }
        } else {
            content = .unchanged
        }
        return SessionMessageUpdate(
            messageID: messageID,
            senderSessionID: try messageFieldPatch(update, "senderSessionId"),
            recipientSessionID: try messageFieldPatch(update, "recipientSessionId"),
            senderMessageID: try messageFieldPatch(update, "senderMessageId"),
            recipientMessageID: try messageFieldPatch(update, "recipientMessageId"),
            content: content
        )
    }

    private static func messageFieldPatch(
        _ update: [String: JsonValue],
        _ key: String
    ) throws -> SubagentPatch<String> {
        guard let raw = update[key] else { return .unchanged }
        if raw.isNull { return .clear }
        guard let value = raw.stringValue else {
            throw ACPCodecError("session_message 字段非法")
        }
        return .set(value)
    }

    static func mapSessionMessageChunk(_ update: [String: JsonValue]) throws -> SessionMessageUpdate {
        guard let messageID = update["messageId"]?.stringValue, !messageID.isEmpty else {
            throw ACPCodecError("session_message_chunk 缺少 messageId")
        }
        guard let rawContent = update["content"], !rawContent.isNull else {
            throw ACPCodecError("session_message_chunk 缺少 content")
        }
        return SessionMessageUpdate(
            messageID: messageID,
            senderSessionID: .unchanged,
            recipientSessionID: .unchanged,
            senderMessageID: .unchanged,
            recipientMessageID: .unchanged,
            content: .append([mapBlock(rawContent)])
        )
    }

    /// 单内容块容错映射：未知结构转为可显示的占位标记。
    static func mapBlock(_ raw: JsonValue) -> SessionMessageBlock {
        if let object = raw.objectValue, let type = object["type"]?.stringValue {
            switch type {
            case "text":
                if let text = object["text"]?.stringValue {
                    return SessionMessageBlock(type: "text", text: truncateField(text))
                }
                return SessionMessageBlock(type: type, text: "[未知内容：\(compactJSON(raw))]")
            case "image", "audio", "resource_link", "resource":
                return SessionMessageBlock(type: type, text: "[\(type)]")
            default:
                return SessionMessageBlock(type: type, text: "[未知内容：\(compactJSON(raw))]")
            }
        }
        return SessionMessageBlock(type: "unknown", text: "[未知内容：\(compactJSON(raw))]")
    }

    static func mapBlocks(_ raw: [JsonValue]) -> [SessionMessageBlock] {
        raw.map(mapBlock)
    }

    // MARK: - 文本/思考块与工具调用

    /// 提取 text 内容块的消息 id 与文本；非 text 块返回 nil。
    static func extractTextChunk(_ update: [String: JsonValue]) -> (messageID: String?, text: String)? {
        guard let content = update["content"]?.objectValue,
              content["type"]?.stringValue == "text",
              let text = content["text"]?.stringValue else {
            return nil
        }
        return (update["messageId"]?.stringValue, truncateField(text))
    }

    /// 解析工具调用 `content` 数组：拼接 text 块、记录首个 diff，并为 terminal/session 块生成占位文本。
    static func parseToolContent(_ content: JsonValue?) -> ParsedContent {
        guard let array = content?.arrayValue, !array.isEmpty else {
            return ParsedContent()
        }
        var texts: [String] = []
        var diff: ParsedDiff?
        for raw in array {
            guard let item = raw.objectValue else { continue }
            let type = item["type"]?.stringValue ?? ""
            if type == "content", let innerRaw = item["content"] {
                if let inner = innerRaw.objectValue,
                   inner["type"]?.stringValue == "text",
                   inner["text"]?.stringValue != nil {
                    texts.append(truncateField(mapBlock(innerRaw).text))
                }
            } else if type == "diff",
                      let path = item["path"]?.stringValue,
                      let newText = item["newText"]?.stringValue {
                if diff == nil {
                    diff = ParsedDiff(
                        path: path,
                        oldText: item["oldText"]?.stringValue.map { truncateField($0) },
                        newText: truncateField(newText)
                    )
                }
            } else if type == "terminal", let terminalID = item["terminalId"]?.stringValue {
                texts.append("[terminal \(terminalID)]")
            } else if type == "session", let sessionID = item["sessionId"]?.stringValue {
                texts.append("[session \(sessionID)]")
            }
        }
        let joined = texts.isEmpty ? nil : truncateField(texts.joined(separator: "\n"))
        return ParsedContent(text: joined, diff: diff)
    }

    /// 解析并去重工具调用位置（按 `path:line`），丢弃空路径；无有效项时返回 `nil`。
    static func parseLocations(_ raw: JsonValue?) -> [ToolLocation]? {
        guard let array = raw?.arrayValue, !array.isEmpty else { return nil }
        var seen: Set<String> = []
        var result: [ToolLocation] = []
        for rawItem in array {
            guard let item = rawItem.objectValue,
                  let path = item["path"]?.stringValue, !path.isEmpty else { continue }
            let line = item["line"]?.intValue
            let key = "\(path):\(line ?? -1)"
            guard seen.insert(key).inserted else { continue }
            result.append(ToolLocation(path: path, line: line))
        }
        return result.isEmpty ? nil : result
    }

    static func mapToolCallUpdate(_ update: [String: JsonValue]) -> ToolCallUpdatePayload {
        let content = parseToolContent(update["content"])
        let locations = parseLocations(update["locations"])
        return ToolCallUpdatePayload(
            title: update["title"]?.stringValue,
            name: update["name"]?.stringValue,
            kind: update["kind"]?.stringValue,
            status: update["status"]?.stringValue,
            rawInput: compactJSON(update["rawInput"]),
            rawOutput: compactJSON(update["rawOutput"]),
            contentText: content.text,
            diffPath: content.diff?.path,
            diffOld: content.diff?.oldText,
            diffNew: content.diff?.newText,
            locations: locations
        )
    }

    // MARK: - 计划、用量与通知

    /// 单个计划包含的最大条目数；超出部分丢弃，避免恶意大数组放大事件与 UI 列表。
    private static let maxPlanEntries = 200

    static func mapPlanEntries(_ update: [String: JsonValue]) -> [PlanStepInfo] {
        let entries = update["entries"]?.arrayValue ?? []
        return entries.prefix(Self.maxPlanEntries).map { raw in
            let entry = raw.objectValue
            return PlanStepInfo(
                content: truncateField(entry?["content"]?.stringValue ?? ""),
                priority: entry?["priority"]?.stringValue,
                status: entry?["status"]?.stringValue
            )
        }
    }

    struct UsagePayload: Equatable {
        let used: Int
        let size: Int
        let model: String?
        let costAmount: Double?
        let currency: String?
    }

    static func mapUsage(_ update: [String: JsonValue]) -> UsagePayload? {
        let used = update["used"]?.intValue ?? 0
        let size = update["size"]?.intValue ?? 0
        guard size > 0 else { return nil }
        var model: String?
        if let meta = update["_meta"]?.objectValue {
            for key in meta.keys.sorted() where key.lowercased().contains("model") {
                if let value = meta[key]?.stringValue {
                    model = value
                    break
                }
            }
        }
        let cost = update["cost"]?.objectValue
        let amount = cost?["amount"]?.doubleValue
        let currency = cost?["currency"]?.stringValue
        return UsagePayload(used: used, size: size, model: model, costAmount: amount, currency: currency)
    }

    static func mapNotice(
        _ update: [String: JsonValue]
    ) -> (severity: String, title: String, detail: String?) {
        (
            truncateField(update["severity"]?.stringValue ?? "info"),
            // 缺省标题留空，由 UI 层按当前语言回退到本地化的默认通知标题；适配层不生成用户可见文案。
            truncateField(update["title"]?.stringValue ?? ""),
            update["description"]?.stringValue.map { truncateField($0) }
        )
    }
}
