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
    /// - Throws: `GatewayLimitsDraftError`（携带具体字段与原因）或 `GatewayLimitSettingsValidationError`。
    public func makeSettings() throws -> GatewayLimitSettings {
        let settings = GatewayLimitSettings(
            maxConcurrent: try Self.parse(maxConcurrent, field: .maxConcurrent),
            maxDepth: try Self.parse(maxDepth, field: .maxDepth),
            invocationTimeoutSeconds: try Self.parse(invocationTimeout, field: .invocationTimeout),
            permissionTimeoutSeconds: try Self.parse(permissionTimeout, field: .permissionTimeout),
            maxPromptBytes: try Self.parse(maxPromptBytes, field: .maxPromptBytes),
            maxOutputCharacters: try Self.parse(maxOutputCharacters, field: .maxOutputCharacters)
        )
        try settings.validate()
        return settings
    }

    /// 解析单个限额输入；区分「非整数」与「整数越界」，并携带字段标识便于定位输入框。
    private static func parse(_ text: String, field: GatewayLimitsDraftField) throws -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = trimmed.hasPrefix("-") ? String(trimmed.dropFirst()) : trimmed
        guard !body.isEmpty, body.allSatisfy(\.isASCII), body.allSatisfy(\.isNumber) else {
            throw GatewayLimitsDraftError.notAnInteger(field: field)
        }
        guard let value = Int(trimmed) else {
            throw GatewayLimitsDraftError.integerOverflow(field: field)
        }
        return value
    }
}

/// 可编辑限额的字段标识（与设置页输入框标签一致）。
public enum GatewayLimitsDraftField: String, Equatable, Sendable {
    case maxConcurrent
    case maxDepth
    case invocationTimeout
    case permissionTimeout
    case maxPromptBytes
    case maxOutputCharacters
}

/// 限额草稿输入错误：携带出错字段，区分非整数与整数越界。
public enum GatewayLimitsDraftError: Error, LocalizedError, Equatable, Sendable {
    case notAnInteger(field: GatewayLimitsDraftField)
    case integerOverflow(field: GatewayLimitsDraftField)

    public var errorDescription: String? {
        switch self {
        case .notAnInteger(let field):
            return String(
                format: PGI18n.t("gateway_limits_field_must_be_integer"),
                field.rawValue
            )
        case .integerOverflow(let field):
            return String(
                format: PGI18n.t("gateway_limits_field_integer_overflow"),
                field.rawValue
            )
        }
    }
}
