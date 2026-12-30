import Foundation

/// 注入的网关限制。App 使用默认值，测试可缩短超时或压缩并发上限。
public struct GatewayLimits: Sendable, Equatable {
    /// 最大并发活动调用数。
    public var maxConcurrent: Int
    /// 调用链最大长度（含目标 Agent）。
    public var maxDepth: Int
    /// 单次调用从开始到终态的最长持续时间。
    public var invocationTimeout: Duration
    /// 单个权限请求等待用户响应的最长时间。
    public var permissionTimeout: Duration
    /// 快照 output 保留的最大字符数，超出截断。
    public var maxOutputCharacters: Int
    /// EventBus 保留的事件历史条数上限。
    public var eventHistoryLimit: Int
    /// 内存中保留的已结束根调用数量上限。
    public var finishedRootLimit: Int
    /// prompt 允许的最大 UTF-8 字节数。
    public var maxPromptBytes: Int
    /// ACP 单行 JSON-RPC 帧允许的最大字节数。
    public var maxLineBytes: Int
    /// 每个 Agent 进程 stderr 环形缓冲的字节容量。
    public var stderrRingBytes: Int
    /// 错误中附带 stderr 尾部截取的字符数上限。
    public var stderrTailCharacters: Int

    /// 创建限制配置，各参数默认值与 `default` 一致。
    public init(
        maxConcurrent: Int = 16,
        maxDepth: Int = 4,
        invocationTimeout: Duration = .seconds(300),
        permissionTimeout: Duration = .seconds(120),
        maxOutputCharacters: Int = 32_000,
        eventHistoryLimit: Int = 500,
        finishedRootLimit: Int = 50,
        maxPromptBytes: Int = 64_000,
        maxLineBytes: Int = 4 * 1024 * 1024,
        stderrRingBytes: Int = 16 * 1024,
        stderrTailCharacters: Int = 2_000
    ) {
        self.maxConcurrent = maxConcurrent
        self.maxDepth = maxDepth
        self.invocationTimeout = invocationTimeout
        self.permissionTimeout = permissionTimeout
        self.maxOutputCharacters = maxOutputCharacters
        self.eventHistoryLimit = eventHistoryLimit
        self.finishedRootLimit = finishedRootLimit
        self.maxPromptBytes = maxPromptBytes
        self.maxLineBytes = maxLineBytes
        self.stderrRingBytes = stderrRingBytes
        self.stderrTailCharacters = stderrTailCharacters
    }

    /// App 使用的默认值：并发 16、深度 4、调用 300s、权限 120s、输出 32000 字符。
    public static let `default` = GatewayLimits()
}
