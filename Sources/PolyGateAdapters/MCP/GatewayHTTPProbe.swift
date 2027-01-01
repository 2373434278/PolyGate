import Foundation
import os
import PolyGateCore
import PolyGateDomain

/// 通过 HTTP 向本地 `/mcp` 发送 initialize 验票的适配器；若返回 `Mcp-Session-Id` 则用同一凭据 DELETE 回收临时会话。
public struct GatewayHTTPProbe: GatewayProbing {
    private static let logger = Logger(subsystem: "dev.polygate.app", category: "gateway-probe")

    public init() {}

    public func probe(token: String, url: URL) async -> GatewayProbeOutcome {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 4
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        let clientVersion = AppVersion.currentVersionString
        request.httpBody = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"PolyGateProbe\",\"version\":\"\(clientVersion)\"}}}".utf8)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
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
                Task.detached(priority: .utility) {
                    do {
                        let (_, deleteResponse) = try await URLSession.shared.data(for: delete)
                        guard let deleteHTTP = deleteResponse as? HTTPURLResponse,
                              (200..<300).contains(deleteHTTP.statusCode) else {
                            let deleteStatus = (deleteResponse as? HTTPURLResponse)?.statusCode
                            Self.logger.debug("temporary MCP session cleanup failed: status \(deleteStatus ?? -1, privacy: .public)")
                            return
                        }
                    } catch {
                        Self.logger.debug("temporary MCP session cleanup failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
            return GatewayProbeOutcome(statusCode: status, body: body, failureMessage: nil)
        } catch {
            return GatewayProbeOutcome(
                statusCode: nil,
                body: error.localizedDescription,
                failureMessage: error.localizedDescription
            )
        }
    }
}
