import Foundation

/// 每次调用可选择的审批/权限模式。
///
/// - `manual`：切换 Agent 到需要客户端逐次审批的手动模式（仅策略表支持时生效）。
/// - `agentDefault`：不切换，沿用 Agent 自身的默认模式。
/// - `mode(id)`：切换到 Agent 在 `configOptions`/`modes` 中上报的指定模式 id。
public enum ApprovalMode: Hashable, Sendable, Codable {
    /// 手动审批模式：工具调用前由 ACP 客户端逐次确认。
    case manual
    /// 沿用 Agent 默认模式，不发送模式切换请求。
    case agentDefault
    /// 切换到 Agent 上报的指定模式 id。
    case mode(String)

    /// 从持久化/协议字符串解析审批模式选择。
    ///
    /// 接受 `manual`、`agent-default` 或 `mode:<mode_id>`（模式 id 不能为空）。
    /// - Parameter rawValue: 原始字符串。
    /// - Returns: 解析成功的选择；格式非法时返回 nil。
    public init?(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "manual":
            self = .manual
        case "agent-default":
            self = .agentDefault
        default:
            guard trimmed.lowercased().hasPrefix("mode:") else { return nil }
            let modeID = String(trimmed.dropFirst("mode:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !modeID.isEmpty else { return nil }
            self = .mode(modeID)
        }
    }

    /// 序列化为稳定字符串：`manual`、`agent-default` 或 `mode:<mode_id>`。
    public var rawValue: String {
        switch self {
        case .manual:
            return "manual"
        case .agentDefault:
            return "agent-default"
        case .mode(let modeID):
            return "mode:\(modeID)"
        }
    }

    /// 规范化选择：去除自定义模式 id 的首尾空白；结果为空时返回 nil。
    public func normalized() -> ApprovalMode? {
        guard case .mode(let modeID) = self else { return self }
        let trimmed = modeID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : .mode(trimmed)
    }

    // MARK: - Codable

    /// 解码为单字符串原始值。
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let mode = ApprovalMode(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "非法的审批模式：\(raw)"
            )
        }
        self = mode
    }

    /// 编码为单字符串原始值；`.mode` 先规范化并去除首尾空白，空 id 抛 `EncodingError`，
    /// 保证编码结果一定能被 `init(from:)` 还原为等价选择（编解码对称）。
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        guard let normalized = normalized() else {
            throw EncodingError.invalidValue(
                self,
                EncodingError.Context(codingPath: encoder.codingPath, debugDescription: "审批模式 id 为空，无法编码")
            )
        }
        try container.encode(normalized.rawValue)
    }
}

/// Agent 上报的可选审批/权限模式选项（含展示名）。
public struct ApprovalModeOption: Codable, Sendable, Equatable, Hashable, Identifiable {
    /// 模式 id（已去除首尾空白）；切换请求使用该值。
    public var id: String
    /// 展示名称（已去除首尾空白）；Agent 未提供名称时回退为 `id`。
    public var name: String

    /// 创建模式选项；`id` 与 `name` 均去除首尾空白，`id` 为空白时回退为 `name`（两者都为空时保持空串，
    /// 调用方应过滤此类无效选项），`name` 为空时回退为解析后的 `id`。
    public init(id: String, name: String? = nil) {
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedID = trimmedID.isEmpty ? trimmedName : trimmedID
        self.id = resolvedID
        self.name = trimmedName.isEmpty ? resolvedID : trimmedName
    }
}
