import Foundation

/// `config.json` 中暴露给用户调节的网关限额子集；其余内部限额保持固定默认值。
public struct GatewayLimitSettings: Codable, Sendable, Equatable {
    /// `maxConcurrent` 允许范围。
    public static let maxConcurrentRange = 1...256
    /// `maxDepth` 允许范围。
    public static let maxDepthRange = 1...32
    /// 超时（秒）允许范围。
    public static let timeoutSecondsRange = 1...86_400
    /// `maxPromptBytes` 允许范围。
    public static let maxPromptBytesRange = 1_024...16_777_216
    /// `maxOutputCharacters` 允许范围。
    public static let maxOutputCharactersRange = 1_000...10_000_000

    /// 默认限额：并发 16、深度 4、调用空闲 300s、权限 120s、prompt 64000 B、输出 32000 字符。
    public static let `default` = GatewayLimitSettings()

    /// 最大并发活动调用数。
    public var maxConcurrent: Int
    /// 调用链最大长度（含目标 Agent）。
    public var maxDepth: Int
    /// 单次调用连续无任何可观察进展的最长空闲时间（秒）。
    public var invocationTimeoutSeconds: Int
    /// 单个权限请求等待用户响应的最长时间（秒）。
    public var permissionTimeoutSeconds: Int
    /// prompt 允许的最大 UTF-8 字节数。
    public var maxPromptBytes: Int
    /// 快照 output 保留的最大字符数，超出截断。
    public var maxOutputCharacters: Int

    /// 创建可配置限额，默认值与 `GatewayLimits.default` 对齐。
    public init(
        maxConcurrent: Int = 16,
        maxDepth: Int = 4,
        invocationTimeoutSeconds: Int = 300,
        permissionTimeoutSeconds: Int = 120,
        maxPromptBytes: Int = 64_000,
        maxOutputCharacters: Int = 32_000
    ) {
        self.maxConcurrent = maxConcurrent
        self.maxDepth = maxDepth
        self.invocationTimeoutSeconds = invocationTimeoutSeconds
        self.permissionTimeoutSeconds = permissionTimeoutSeconds
        self.maxPromptBytes = maxPromptBytes
        self.maxOutputCharacters = maxOutputCharacters
    }

    private enum CodingKeys: String, CodingKey {
        case maxConcurrent, maxDepth, invocationTimeoutSeconds, permissionTimeoutSeconds, maxPromptBytes, maxOutputCharacters
    }

    /// 容错解码：缺失字段回退默认值，便于旧版 `config.json` 与部分覆盖配置继续加载。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = GatewayLimitSettings.default
        self.maxConcurrent = try container.decodeIfPresent(Int.self, forKey: .maxConcurrent) ?? defaults.maxConcurrent
        self.maxDepth = try container.decodeIfPresent(Int.self, forKey: .maxDepth) ?? defaults.maxDepth
        self.invocationTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .invocationTimeoutSeconds) ?? defaults.invocationTimeoutSeconds
        self.permissionTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .permissionTimeoutSeconds) ?? defaults.permissionTimeoutSeconds
        self.maxPromptBytes = try container.decodeIfPresent(Int.self, forKey: .maxPromptBytes) ?? defaults.maxPromptBytes
        self.maxOutputCharacters = try container.decodeIfPresent(Int.self, forKey: .maxOutputCharacters) ?? defaults.maxOutputCharacters
    }

    /// 首个非法字段的校验错误；全部合法时为 nil。
    public var validationError: GatewayLimitSettingsValidationError? {
        guard GatewayLimitSettings.maxConcurrentRange.contains(maxConcurrent) else {
            return .maxConcurrentOutOfRange(maxConcurrent)
        }
        guard GatewayLimitSettings.maxDepthRange.contains(maxDepth) else {
            return .maxDepthOutOfRange(maxDepth)
        }
        guard GatewayLimitSettings.timeoutSecondsRange.contains(invocationTimeoutSeconds) else {
            return .invocationTimeoutOutOfRange(invocationTimeoutSeconds)
        }
        guard GatewayLimitSettings.timeoutSecondsRange.contains(permissionTimeoutSeconds) else {
            return .permissionTimeoutOutOfRange(permissionTimeoutSeconds)
        }
        guard GatewayLimitSettings.maxPromptBytesRange.contains(maxPromptBytes) else {
            return .maxPromptBytesOutOfRange(maxPromptBytes)
        }
        guard GatewayLimitSettings.maxOutputCharactersRange.contains(maxOutputCharacters) else {
            return .maxOutputCharactersOutOfRange(maxOutputCharacters)
        }
        return nil
    }

    /// 校验所有可调限额范围。
    /// - Throws: `GatewayLimitSettingsValidationError`。
    public func validate() throws {
        if let validationError {
            throw validationError
        }
    }
}

/// 可调网关限额校验失败原因。
public enum GatewayLimitSettingsValidationError: Error, LocalizedError, Equatable, Sendable {
    case maxConcurrentOutOfRange(Int)
    case maxDepthOutOfRange(Int)
    case invocationTimeoutOutOfRange(Int)
    case permissionTimeoutOutOfRange(Int)
    case maxPromptBytesOutOfRange(Int)
    case maxOutputCharactersOutOfRange(Int)

    public var errorDescription: String? {
        switch self {
        case .maxConcurrentOutOfRange(let value):
            return "maxConcurrent 必须在 1–256 之间（当前 \(value)）"
        case .maxDepthOutOfRange(let value):
            return "maxDepth 必须在 1–32 之间（当前 \(value)）"
        case .invocationTimeoutOutOfRange(let value):
            return "invocationTimeout 必须在 1–86400 秒之间（当前 \(value)）"
        case .permissionTimeoutOutOfRange(let value):
            return "permissionTimeout 必须在 1–86400 秒之间（当前 \(value)）"
        case .maxPromptBytesOutOfRange(let value):
            return "maxPromptBytes 必须在 1024–16777216 字节之间（当前 \(value)）"
        case .maxOutputCharactersOutOfRange(let value):
            return "maxOutputCharacters 必须在 1000–10000000 字符之间（当前 \(value)）"
        }
    }
}
