import Foundation

/// 协议帧摘要与脱敏的纯函数工具。
enum ACPProtocolFrameFormatter {
    /// 生成协议帧的一行摘要，例如 `method #id`、`result #id` 或 `error #id`。
    static func frameSummary(_ dict: [String: Any]) -> String {
        let rawID = dict["id"]
        let id = (rawID is NSNull) ? nil : rawID
        if let method = dict["method"] as? String {
            if let id {
                return "\(method) #\(id)"
            }
            return method
        }
        if let id {
            if let error = dict["error"], !(error is NSNull) { return "error #\(id)" }
            return "result #\(id)"
        }
        return "frame"
    }

    /// 敏感键名片段（已把 `_` 归一化为 `-` 后按包含匹配）。
    private static let sensitiveKeyFragments = [
        "authorization", "api-key", "apikey", "token", "secret", "password", "cookie"
    ]

    /// 键名或 ACP 头名称是否属于需要脱敏的凭据字段。
    static func isSensitiveName(_ name: String) -> Bool {
        let normalized = name.lowercased().replacingOccurrences(of: "_", with: "-")
        return sensitiveKeyFragments.contains { normalized.contains($0) }
    }

    /// 递归脱敏协议帧中的敏感值：敏感键名下的任意非 `null` 值以及 ACP `{name, value}` 敏感头替换为 `***`。
    static func redactSensitiveProtocolValues(_ value: Any) -> Any {
        if let array = value as? [Any] {
            return array.map { redactSensitiveProtocolValues($0) }
        }
        guard var dict = value as? [String: Any] else { return value }
        for key in Array(dict.keys) {
            guard let child = dict[key] else { continue }
            if isSensitiveName(key) {
                if !(child is NSNull) {
                    dict[key] = "***"
                }
            } else {
                dict[key] = redactSensitiveProtocolValues(child)
            }
        }
        if let name = dict["name"] as? String,
           isSensitiveName(name),
           let headerValue = dict["value"],
           !(headerValue is NSNull) {
            dict["value"] = "***"
        }
        return dict
    }
}
