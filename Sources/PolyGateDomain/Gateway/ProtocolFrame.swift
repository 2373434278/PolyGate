import Foundation

/// 协议帧通道。
public enum ProtocolChannel: String, Codable, Sendable, Equatable {
    /// MCP HTTP 网关帧。
    case mcp
    /// ACP 子进程 JSON-RPC 帧。
    case acp
}

/// 协议帧方向：send = 本端发出，receive = 本端收到。
public enum ProtocolDirection: String, Codable, Sendable, Equatable {
    /// 本端发出的帧。
    case send
    /// 本端收到的帧。
    case receive
}

/// 检查器「协议」页展示的原始 JSON-RPC 帧。
public struct ProtocolFrame: Codable, Sendable, Equatable, Identifiable {
    /// 帧记录唯一 id；默认使用小写 UUID。
    public var id: String
    /// 关联调用 id；无调用归属（如全局握手）时为 nil。
    public var invocationID: String?
    /// 帧捕获时间。
    public var timestamp: Date
    /// 协议通道（MCP 或 ACP）。
    public var channel: ProtocolChannel
    /// 帧方向（本端发出或收到）。
    public var direction: ProtocolDirection
    /// 原始 JSON-RPC 帧文本。
    public var payload: String
    /// 便于列表展示的摘要；默认为空字符串。
    public var summary: String

    /// 创建协议帧记录；默认生成小写 UUID 与当前时间，`summary` 为空。
    public init(
        id: String = UUID().uuidString.lowercased(),
        invocationID: String? = nil,
        timestamp: Date = Date(),
        channel: ProtocolChannel,
        direction: ProtocolDirection,
        payload: String,
        summary: String = ""
    ) {
        self.id = id
        self.invocationID = invocationID
        self.timestamp = timestamp
        self.channel = channel
        self.direction = direction
        self.payload = payload
        self.summary = summary
    }
}
