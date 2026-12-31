import Foundation

/// 网关配置校验失败原因：端口范围与 ingressToken 非空规则的统一错误类型。
public enum GatewayConfigValidationError: Error, LocalizedError, Equatable, Sendable {
    /// 端口不在 `GatewayConfig.portRange` 内。
    case portOutOfRange(Int)
    /// ingressToken 为空或仅空白。
    case emptyIngressToken
    /// 可调网关限额非法。
    case invalidLimits(GatewayLimitSettingsValidationError)

    /// 本地化错误描述。
    public var errorDescription: String? {
        switch self {
        case .portOutOfRange(let port):
            return "端口必须在 1024–65535 之间（当前 \(port)）"
        case .emptyIngressToken:
            return "ingressToken 不能为空"
        case .invalidLimits(let error):
            return error.localizedDescription
        }
    }
}

/// `config.json` 的内容：`port`、`ingressToken` 与可调网关限额 `limits`。
public struct GatewayConfig: Codable, Sendable, Equatable {
    /// 默认监听端口。
    public static let defaultPort = 7432
    /// 允许用户配置的端口范围（非特权端口）。
    public static let portRange = 1024...65535

    /// 网关监听端口；持久化为 JSON 字段 `port`。
    public var port: Int
    /// 外部 MCP 调用方必须携带的入口 bearer 令牌；持久化为 JSON 字段 `ingressToken`。
    public var ingressToken: String
    /// 可调网关限额；缺失时回退 `GatewayLimitSettings.default`。
    public var limits: GatewayLimitSettings

    /// 创建网关配置；端口默认使用 `defaultPort`，限额默认使用 `GatewayLimitSettings.default`。
    public init(
        port: Int = GatewayConfig.defaultPort,
        ingressToken: String,
        limits: GatewayLimitSettings = .default
    ) {
        self.port = port
        self.ingressToken = ingressToken
        self.limits = limits
    }

    private enum CodingKeys: String, CodingKey {
        case port, ingressToken, limits
    }

    /// 容错解码：`port` 缺失时回退 `defaultPort`，`limits` 缺失或字段不全时回退默认值；`ingressToken` 必填，缺失或类型错误仍视为损坏。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.port = try container.decodeIfPresent(Int.self, forKey: .port) ?? GatewayConfig.defaultPort
        self.ingressToken = try container.decode(String.self, forKey: .ingressToken)
        self.limits = try container.decodeIfPresent(GatewayLimitSettings.self, forKey: .limits) ?? .default
    }

    /// 首次校验失败原因；配置合法时为 nil。
    public var validationError: GatewayConfigValidationError? {
        guard GatewayConfig.portRange.contains(port) else {
            return .portOutOfRange(port)
        }
        guard !ingressToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .emptyIngressToken
        }
        if let limitError = limits.validationError {
            return .invalidLimits(limitError)
        }
        return nil
    }

    /// 校验端口范围、ingressToken 非空与可调限额范围，供持久化与 UI 复用同一规则。
    /// - Throws: `GatewayConfigValidationError`。
    public func validate() throws {
        if let validationError {
            throw validationError
        }
    }
}
