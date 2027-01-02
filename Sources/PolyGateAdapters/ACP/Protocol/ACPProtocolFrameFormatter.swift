import Foundation
import PolyGateDomain

/// 协议帧摘要与脱敏的纯函数工具。
enum ACPProtocolFrameFormatter {
    /// 摘要最大字符数；避免超长方法名或 id 放大日志/协议帧载荷。
    private static let maxSummaryCharacters = 256

    /// 生成协议帧的一行摘要，例如 `method #id`、`result #id` 或 `error #id`。
    /// 方法名与 id 来自不可信帧文本，统一做单行化、控制序列清理、密钥脱敏与长度截断。
    static func frameSummary(_ dict: [String: Any]) -> String {
        let rawID = dict["id"]
        let id = (rawID is NSNull) ? nil : rawID
        let raw: String
        if let method = dict["method"] as? String {
            if let id {
                raw = "\(method) #\(id)"
            } else {
                raw = method
            }
        } else if let id {
            raw = (dict["error"] != nil && !(dict["error"] is NSNull)) ? "error #\(id)" : "result #\(id)"
        } else {
            raw = "frame"
        }
        let sanitized = SensitiveText.singleLineRedacted(raw)
        if sanitized.count <= maxSummaryCharacters {
            return sanitized
        }
        return String(sanitized.prefix(maxSummaryCharacters))
    }

    /// 可直接作为敏感键名的单词 token。
    private static let sensitiveKeyTokens: Set<String> = [
        "authorization", "auth", "credential", "credentials", "passwd", "password", "pwd",
        "secret", "secrets", "cookie", "cookies", "apikey", "privatekey", "sessionkey",
        "accesskey", "secretkey"
    ]

    /// 由连字符连接、整体视为凭据的敏感键名片段。
    private static let sensitiveCompoundFragments = [
        "api-key", "private-key", "session-key", "access-key", "secret-key"
    ]

    /// 仅作为末尾 token 时才敏感的键名 token（避免 `tokenCount` 等用量字段被误脱敏）。
    private static let sensitiveFinalTokens: Set<String> = [
        "token", "accesstoken", "refreshtoken", "authtoken", "sessiontoken", "idtoken",
        "apitoken", "bearertoken", "clientsecret", "userpassword"
    ]

    /// 把键名按 `_`、`-`、非字母数字以及 camelCase 边界切为小写 token。
    private static func keyTokens(_ name: String) -> [String] {
        var normalized = ""
        var previous: Character?
        for character in name {
            if character == "_" || character == "-" {
                normalized.append("-")
            } else {
                if character.isUppercase, let previous,
                   previous.isLowercase || previous.isNumber {
                    normalized.append("-")
                }
                normalized.append(contentsOf: String(character).lowercased())
            }
            previous = character
        }
        return normalized.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    /// 键名或 ACP 头名称是否属于需要脱敏的凭据字段。
    /// 采用 token 级判断：`Authorization`、`X-Api-Key`、`password`、`private_key` 等命中，
    /// `inputTokens`、`maxTokens`、`tokenCount` 等用量/计数类字段不误判。
    static func isSensitiveName(_ name: String) -> Bool {
        let tokens = keyTokens(name)
        if tokens.contains(where: sensitiveKeyTokens.contains) { return true }
        let normalized = tokens.joined(separator: "-")
        if sensitiveCompoundFragments.contains(where: { normalized.contains($0) }) { return true }
        if let last = tokens.last, sensitiveFinalTokens.contains(last) { return true }
        return false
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
