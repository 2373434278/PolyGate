import Foundation

/// 更新后启动确认失败原因；仅在组合根记录脱敏日志，不直接展示给用户。
public enum UpdateStartupConfirmationError: Error, LocalizedError, Sendable, Equatable {
    /// 确认环境变量缺失或标记路径不在更新目录的固定位置。
    case invalidPath
    /// 请求确认的版本缺失或为空。
    case missingRequestedVersion(current: String?)
    /// 请求确认的版本无法解析、缺失（兼容空串哨兵），或与当前运行版本不一致。
    case versionMismatch(requested: String, current: String?)

    /// 本地化错误描述；`versionMismatch` 的请求版本为空串时按缺失渲染，避免日志出现“请求 ，当前 …”。
    public var errorDescription: String? {
        switch self {
        case .invalidPath:
            return "更新启动确认路径无效"
        case .missingRequestedVersion(let current):
            return "更新启动确认版本缺失（当前 \(current ?? "未知")）"
        case .versionMismatch(let requested, let current):
            let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return "更新启动确认版本缺失（当前 \(current ?? "未知")）"
            }
            return "更新启动确认版本不匹配（请求 \(trimmed)，当前 \(current ?? "未知")）"
        }
    }
}
