import Foundation

/// 运行时与插件操作失败的稳定诊断分类，帮助 UI 与支持人员区分网络、权限、包与完整性等根因。
public enum RuntimeFailureDiagnostic: String, Codable, Sendable, Equatable, CaseIterable {
    /// DNS 解析失败。
    case networkDNS = "NETWORK_DNS"
    /// 网络连接失败或被拒绝。
    case networkConnection = "NETWORK_CONNECTION"
    /// 请求或子进程超时。
    case networkTimeout = "NETWORK_TIMEOUT"
    /// TLS 握手或证书校验失败。
    case tlsFailure = "TLS_FAILURE"
    /// 下载地址不在信任域。
    case untrustedSource = "UNTRUSTED_SOURCE"
    /// 远端返回非 2xx HTTP 状态。
    case httpError = "HTTP_ERROR"
    /// 响应或文件超过大小上限。
    case sizeLimitExceeded = "SIZE_LIMIT_EXCEEDED"
    /// 文件系统权限不足。
    case permissionDenied = "PERMISSION_DENIED"
    /// 磁盘空间不足。
    case diskFull = "DISK_FULL"
    /// npm 包不存在。
    case packageNotFound = "PACKAGE_NOT_FOUND"
    /// npm 包版本不存在。
    case versionNotFound = "VERSION_NOT_FOUND"
    /// 摘要、锁文件、版本或入口与预期不一致。
    case integrityMismatch = "INTEGRITY_MISMATCH"
    /// 托管 Bun 可执行文件不可用或无法启动。
    case runtimeUnavailable = "RUNTIME_UNAVAILABLE"
    /// Bun 版本或平台与目标包不兼容。
    case runtimeIncompatible = "RUNTIME_INCOMPATIBLE"
    /// 生命周期脚本被禁用导致安装失败。
    case lifecycleScriptBlocked = "LIFECYCLE_SCRIPT_BLOCKED"
    /// 压缩包损坏或解压失败。
    case archiveCorrupt = "ARCHIVE_CORRUPT"
    /// 二进制架构与当前进程不匹配。
    case architectureMismatch = "ARCHITECTURE_MISMATCH"
    /// Bun 离线自检失败。
    case selfTestFailure = "SELF_TEST_FAILURE"
    /// 被安全公告、发布冷静期或弃用策略拒绝。
    case securityPolicyRejected = "SECURITY_POLICY_REJECTED"
    /// 运行时更新检查的发布元数据、摘要或版本校验失败。
    case updateCheckFailed = "UPDATE_CHECK_FAILED"
    /// 共享的运行时更新检查任务被其他调用取消。
    case updateCheckCancelled = "UPDATE_CHECK_CANCELLED"

    /// 对应本地化文案 key；中英文词条必须同时存在。
    public var localizationKey: String {
        "failure_diagnostic_\(rawValue.lowercased())"
    }

    /// 从错误消息与子进程输出片段推断诊断分类。
    /// - Parameters:
    ///   - message: 面向用户的错误消息。
    ///   - outputTail: 子进程输出尾部（可选）。
    /// - Returns: 匹配的分类；无法判断时返回 `nil`。
    public static func classify(message: String, outputTail: String? = nil) -> RuntimeFailureDiagnostic? {
        guard !message.isEmpty || !(outputTail ?? "").isEmpty else { return nil }
        let combined = ([message, outputTail ?? ""].joined(separator: "\n")).lowercased()
        if combined.contains("selftest failed") || combined.contains("self-test") || combined.contains("自检") {
            return .selfTestFailure
        }
        if combined.contains("enotfound") || combined.contains("eai_again")
            || combined.contains("could not resolve host") || combined.contains("nodename nor servname") {
            return .networkDNS
        }
        if combined.contains("certificate") || combined.contains("tls handshake")
            || combined.contains("tls failure") || combined.contains("ssl error")
            || combined.contains("ssl handshake") || combined.contains("ssl routines")
            || combined.contains("nsurlerrordomain -120") {
            return .tlsFailure
        }
        if combined.contains("timed out") || combined.contains("timedout") || combined.contains("timeout")
            || combined.contains("etimedout") || combined.contains("nsurlerrordomain -1001")
            || combined.contains("超时") {
            return .networkTimeout
        }
        if combined.contains("econnrefused") || combined.contains("econnreset")
            || combined.contains("connection dropped") || combined.contains("connection reset")
            || combined.contains("connection lost") || combined.contains("connection refused")
            || combined.contains("network is unreachable") || combined.contains("not connected to the internet")
            || combined.contains("offline mode") || combined.contains("you are offline")
            || combined.contains("device is offline") || combined.contains("网络连接")
            || combined.contains("无法连接网络") || combined.contains("网络不可达") {
            return .networkConnection
        }
        if combined.contains("eacces") || combined.contains("eperm")
            || combined.contains("operation not permitted") || combined.contains("permission denied")
            || combined.contains("权限不足") {
            return .permissionDenied
        }
        if combined.contains("enospc") || combined.contains("no space left") || combined.contains("disk full")
            || combined.contains("空间不足") {
            return .diskFull
        }
        if combined.contains("eintegrity") || combined.contains("integrity checksum")
            || combined.contains("sha-256") || combined.contains("sha-512") || combined.contains("校验和")
            || combined.contains("checksum mismatch") {
            return .integrityMismatch
        }
        if combined.contains("no matching version") || combined.contains("version not found")
            || combined.contains("etarget") || combined.contains("could not find version")
            || combined.contains("版本不存在") {
            return .versionNotFound
        }
        if combined.contains("404 not found") || combined.contains("package not found")
            || combined.contains("npm error 404") || combined.contains("not found in registry")
            || combined.contains("包不存在") {
            return .packageNotFound
        }
        if combined.contains("requires bun") || combined.contains("unsupported bun")
            || combined.contains("unsupported node") || combined.contains("unsupported version")
            || combined.contains("engines field") || combined.contains("engines.node")
            || combined.contains("engines.bun") || combined.contains("engines requirement")
            || combined.contains("not compatible") || combined.contains("不兼容") {
            return .runtimeIncompatible
        }
        if combined.contains("ignore-scripts") || combined.contains("blocked script")
            || combined.contains("scripts are disabled") || combined.contains("脚本被禁用") {
            return .lifecycleScriptBlocked
        }
        if combined.contains("security policy") || combined.contains("advisory policy")
            || combined.contains("deprecation policy") || combined.contains("minimum release age")
            || combined.contains("安全公告") || combined.contains("弃用策略")
            || combined.contains("冷静期") {
            return .securityPolicyRejected
        }
        return nil
    }
}
