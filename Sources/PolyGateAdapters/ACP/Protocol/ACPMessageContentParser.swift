import CoreFoundation
import Foundation
import PolyGateDomain

/// ACP 富更新（工具调用等）字段的纯解析逻辑。
enum ACPMessageContentParser {
    /// 从工具内容中提取的首个 diff 片段。
    struct ParsedDiff {
        let path: String
        let oldText: String?
        let newText: String
    }

    /// 工具调用内容解析结果：聚合的文本与首个 diff。
    struct ParsedContent {
        var text: String?
        var diff: ParsedDiff?
    }

    /// 将任意 JSON 值转为适合展示的文本；对象按键排序序列化，`nil`/`NSNull` 返回 `nil`，结果会截断。
    static func jsonText(_ value: Any?) -> String? {
        guard let value else { return nil }
        if value is NSNull { return nil }
        if let string = value as? String { return truncateField(string) }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            return truncateField(text)
        }
        return truncateField(String(describing: value))
    }

    /// 单条工具/协议字段上限，避免 4 MiB 行在事件历史与 UI 中成倍复制。
    static func truncateField(_ text: String, limit: Int = 128 * 1024) -> String {
        ProtocolFramePayload.truncate(text, limit: limit) {
            "\n…[truncated field: \($0) bytes total]"
        }
    }

    /// 解析工具调用 `content` 数组：拼接 text 块、记录首个 diff，并为 terminal 块生成占位文本。
    static func parseToolContent(_ content: [[String: Any]]?) -> ParsedContent {
        guard let content, !content.isEmpty else { return ParsedContent() }
        var texts: [String] = []
        var diff: ParsedDiff?
        for item in content {
            let type = item["type"] as? String ?? ""
            if type == "content", let inner = item["content"] as? [String: Any] {
                if inner["type"] as? String == "text", let text = inner["text"] as? String {
                    texts.append(truncateField(text))
                }
            } else if type == "diff",
                      let path = item["path"] as? String,
                      let newText = item["newText"] as? String {
                if diff == nil {
                    diff = ParsedDiff(
                        path: path,
                        oldText: (item["oldText"] as? String).map { truncateField($0) },
                        newText: truncateField(newText)
                    )
                }
            } else if type == "terminal", let terminalID = item["terminalId"] as? String {
                texts.append("[terminal \(terminalID)]")
            }
        }
        // 对拼接后的整体再次截断，避免多个文本块突破单字段上限。
        let joined = texts.isEmpty ? nil : truncateField(texts.joined(separator: "\n"))
        return ParsedContent(text: joined, diff: diff)
    }

    /// 解析并去重工具调用位置（按 `path:line`），丢弃空路径；无有效项时返回 `nil`。
    static func parseLocations(_ raw: [[String: Any]]?) -> [ToolLocation]? {
        guard let raw, !raw.isEmpty else { return nil }
        var seen = Set<String>()
        var result: [ToolLocation] = []
        for item in raw {
            guard let path = item["path"] as? String, !path.isEmpty else { continue }
            let line = (item["line"] as? NSNumber)?.intValue
            let key = "\(path):\(line ?? -1)"
            guard seen.insert(key).inserted else { continue }
            result.append(ToolLocation(path: path, line: line))
        }
        return result.isEmpty ? nil : result
    }
}
