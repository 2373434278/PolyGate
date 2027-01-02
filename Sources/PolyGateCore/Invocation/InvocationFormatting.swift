import Foundation
import PolyGateDomain

/// 调用协调中与 actor 状态无关的纯格式化/错误规范化辅助函数。
enum InvocationFormatting {
    /// 将探测阶段错误规范化为 `GatewayError`：保留已有网关错误，取消转为 `cancelled`，其余转为 `agentError`。
    static func probeError(_ error: Error) -> GatewayError {
        normalize(error, defaultCode: .agentError, messagePrefix: "探测模型失败：")
    }

    /// 将调用阶段错误规范化为 `GatewayError`：保留已有网关错误，取消转为 `cancelled`，其余转为 `targetExited`。
    static func mapError(_ error: Error) -> GatewayError {
        normalize(error, defaultCode: .targetExited, messagePrefix: "目标 Agent 异常结束：")
    }

    /// 统一的错误规范化：保留已有网关错误，取消转为 `cancelled`，其余使用给定错误码与消息前缀包装。
    private static func normalize(
        _ error: Error,
        defaultCode: GatewayErrorCode,
        messagePrefix: String
    ) -> GatewayError {
        if let gateway = error as? GatewayError {
            return gateway
        }
        if error is CancellationError {
            return GatewayError(code: .cancelled, message: "调用已取消")
        }
        return GatewayError(code: defaultCode, message: "\(messagePrefix)\(error.localizedDescription)")
    }

    /// 判断 Agent 是否在策略表中声明支持强制切换手动权限审批模式。
    static func requiresManualPermissionApproval(for agent: AgentConfig) -> Bool {
        PermissionModePolicy.policy(for: agent)?.requiresManualApprovalMode ?? false
    }

    /// 生成时间线用的提示摘要：换行替换为空格，超过 40 字符截断并加省略号。
    static func promptSummary(_ prompt: String) -> String {
        let normalized = prompt
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        if normalized.count <= 40 {
            return "\"\(normalized)\""
        }
        return "\"\(normalized.prefix(40))…\""
    }

    /// 将时长格式化为整数秒或一位小数的秒数文本。
    static func secondsText(_ duration: Duration) -> String {
        let components = duration.components
        if components.attoseconds == 0 {
            return String(components.seconds)
        }
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        return String(format: "%.1f", seconds)
    }

    /// 生成会话条目用的短随机 ID（12 位小写十六进制），无需访问 actor 状态。
    static func shortID() -> String {
        String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(12))
    }
}
