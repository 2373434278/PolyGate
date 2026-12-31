import Foundation
import PolyGateDomain

/// 设置页可调限额输入草稿；以字符串承载输入框内容，保存时统一解析与校验。
public struct GatewayLimitsDraft: Equatable, Sendable {
    /// 并发上限输入。
    public var maxConcurrent: String
    /// 调用深度上限输入。
    public var maxDepth: String
    /// 调用空闲超时（秒）输入。
    public var invocationTimeout: String
    /// 权限等待超时（秒）输入。
    public var permissionTimeout: String
    /// prompt 字节上限输入。
    public var maxPromptBytes: String
    /// 输出字符上限输入。
    public var maxOutputCharacters: String

    /// 以默认值初始化草稿。
    public init(settings: GatewayLimitSettings = .default) {
        self.maxConcurrent = String(settings.maxConcurrent)
        self.maxDepth = String(settings.maxDepth)
        self.invocationTimeout = String(settings.invocationTimeoutSeconds)
        self.permissionTimeout = String(settings.permissionTimeoutSeconds)
        self.maxPromptBytes = String(settings.maxPromptBytes)
        self.maxOutputCharacters = String(settings.maxOutputCharacters)
    }

    /// 以配置中的限额初始化草稿。
    public init(config: GatewayConfig) {
        self.init(settings: config.limits)
    }

    /// 解析并校验草稿。
    /// - Returns: 通过范围校验的限额设置。
    /// - Throws: `GatewayLimitsDraftError.notAnInteger` 或 `GatewayLimitSettingsValidationError`。
    public func makeSettings() throws -> GatewayLimitSettings {
        func parse(_ text: String) throws -> Int {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = Int(trimmed) else {
                throw GatewayLimitsDraftError.notAnInteger
            }
            return value
        }
        let settings = GatewayLimitSettings(
            maxConcurrent: try parse(maxConcurrent),
            maxDepth: try parse(maxDepth),
            invocationTimeoutSeconds: try parse(invocationTimeout),
            permissionTimeoutSeconds: try parse(permissionTimeout),
            maxPromptBytes: try parse(maxPromptBytes),
            maxOutputCharacters: try parse(maxOutputCharacters)
        )
        try settings.validate()
        return settings
    }
}

/// 限额草稿输入非整数错误。
public enum GatewayLimitsDraftError: Error, LocalizedError, Equatable, Sendable {
    case notAnInteger

    public var errorDescription: String? {
        PGI18n.t("gateway_limits_must_be_integers")
    }
}
