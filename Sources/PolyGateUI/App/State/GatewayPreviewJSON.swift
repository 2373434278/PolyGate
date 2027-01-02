import Foundation
import PolyGateDomain

/// 网关与 Agent 配置的只读预览格式化，供设置页/Agent 管理页展示与复制。
enum GatewayPreviewJSON {
    /// 将字符串编码为 JSON 字符串内容（去掉外层引号）；外层引号按 UTF-8 字节裁剪，避免前导组合字符破坏裁剪。
    /// 编码失败时使用手工转义兜底，保证返回值始终可安全嵌入 JSON 字符串。
    private static func jsonEscaped(_ value: String) -> String {
        if let data = try? JSONEncoder().encode(value),
           data.count >= 2,
           data.first == 0x22,
           data.last == 0x22 {
            return String(decoding: data.dropFirst().dropLast(), as: UTF8.self)
        }
        var escaped = ""
        escaped.reserveCapacity(value.utf8.count)
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\t": escaped += "\\t"
            default:
                if scalar.value < 0x20 {
                    escaped += String(format: "\\u%04x", scalar.value)
                } else {
                    escaped.unicodeScalars.append(scalar)
                }
            }
        }
        return escaped
    }

    /// 固定格式的 MCP 客户端配置 JSON；token 经 JSON 转义。
    static func mcpConfigJSON(port: Int, token: String) -> String {
        let escaped = jsonEscaped(token)
        return "{\"mcpServers\":{\"polygate\":{\"type\":\"http\",\"url\":\"http://127.0.0.1:\(port)/mcp\",\"headers\":{\"Authorization\":\"Bearer \(escaped)\"}}}}"
    }

    /// 隐藏 token 时的 MCP 配置预览文本。
    static func maskedMCPConfigJSON(port: Int) -> String {
        mcpConfigJSON(port: port, token: "••••••••")
    }

    /// 格式化 config.json 预览；`maskingToken` 为真时隐藏 ingressToken。
    /// 配置缺失或编码失败时返回 `"{}"`，调用方据此展示空配置占位而非真实内容。
    static func configJSON(_ config: GatewayConfig?, maskingToken: Bool) -> String {
        guard var config else { return "{}" }
        if maskingToken { config.ingressToken = "••••••••" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(config) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// 格式化 agents.json 预览；`maskingEnvironment` 为真时隐藏环境变量值。编码失败时返回 `[]`。
    static func agentsJSON(_ agents: [AgentConfig], maskingEnvironment: Bool = false) -> String {
        let output: [AgentConfig]
        if maskingEnvironment {
            output = agents.map { agent in
                var masked = agent
                masked.environment = masked.environment.mapValues { _ in "<redacted>" }
                return masked
            }
        } else {
            output = agents
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(output) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }
}
