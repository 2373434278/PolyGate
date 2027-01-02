import Foundation
import os
import PolyGateCore
import PolyGateDomain

/// 通过 HTTP 向本地 `/mcp` 发送 initialize 验票的适配器；若返回 `Mcp-Session-Id` 则用同一凭据 DELETE 回收临时会话。
public struct GatewayHTTPProbe: GatewayProbing {
    private static let logger = Logger(subsystem: "dev.polygate.app", category: "gateway-probe")

    private let session: URLSession

    /// 创建探测器；可注入自定义 URLSession 以便测试真实 POST / DELETE 行为。
    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func probe(token: String, url: URL) async -> GatewayProbeOutcome {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 4
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        guard let body = Self.makeInitializeBody(clientVersion: AppVersion.currentVersionString) else {
            let message = "无法编码 initialize 请求"
            return GatewayProbeOutcome(statusCode: nil, body: message, failureMessage: message)
        }
        request.httpBody = body
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                let message = "响应不是 HTTP 响应"
                return GatewayProbeOutcome(statusCode: nil, body: message, failureMessage: message)
            }
            let status = http.statusCode
            let body = String(decoding: data.prefix(240), as: UTF8.self)
            // 有效验票会在服务端创建一个临时 MCP 会话；用同一凭据 DELETE 回收，避免会话泄漏。
            // 清理放到脱离调用方取消的后台任务中：视图消失导致的取消不应让 DELETE 静默丢失；
            // 同时检查 DELETE 的状态码/错误并记录，避免清理失败毫无记录。
            if let sessionID = http.value(forHTTPHeaderField: "Mcp-Session-Id") {
                var delete = URLRequest(url: url)
                delete.httpMethod = "DELETE"
                delete.timeoutInterval = 2
                delete.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                delete.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
                let session = self.session
                Task.detached(priority: .utility) {
                    do {
                        let (_, deleteResponse) = try await session.data(for: delete)
                        guard let deleteHTTP = deleteResponse as? HTTPURLResponse,
                              (200..<300).contains(deleteHTTP.statusCode) else {
                            let deleteStatus = (deleteResponse as? HTTPURLResponse)?.statusCode
                            Self.logger.error("temporary MCP session cleanup failed: status \(deleteStatus ?? -1, privacy: .public)")
                            return
                        }
                    } catch {
                        Self.logger.error("temporary MCP session cleanup failed: \(SensitiveText.errorDescription(error), privacy: .public)")
                    }
                }
            }
            return GatewayProbeOutcome(statusCode: status, body: body, failureMessage: nil)
        } catch {
            let description = SensitiveText.errorDescription(error)
            return GatewayProbeOutcome(
                statusCode: nil,
                body: description,
                failureMessage: description
            )
        }
    }

    /// 构造 MCP initialize 请求体，通过结构化序列化避免版本字符串拼接破坏 JSON。
    ///
    /// - Parameter clientVersion: 对外声明的 PolyGate 版本字符串。
    /// - Returns: JSON 请求体；序列化失败时记录日志并返回 `nil`。
    private static func makeInitializeBody(clientVersion: String) -> Data? {
        let clientInfo: [String: String] = [
            "name": "PolyGateProbe",
            "version": clientVersion,
        ]
        let params: [String: Any] = [
            "protocolVersion": "2025-06-18",
            "capabilities": [String: String](),
            "clientInfo": clientInfo,
        ]
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": params,
        ]
        do {
            return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        } catch {
            Self.logger.error("failed to encode initialize request: \(SensitiveText.errorDescription(error), privacy: .public)")
            return nil
        }
    }
}
