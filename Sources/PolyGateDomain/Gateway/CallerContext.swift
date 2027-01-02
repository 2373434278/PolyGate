import Foundation

/// 调用来源：外部 MCP 客户端，或某个 Agent 的子调用。
public enum CallerSource: Codable, Sendable, Equatable, Hashable {
    /// 外部 MCP 客户端直接调用。
    case external
    /// 由某个 Agent 作为工具调用发起；关联值为该 Agent 的配置 id。
    case agent(String)

    /// Agent 来源时返回对应 Agent id，外部来源为 nil。
    public var agentID: String? {
        if case .agent(let id) = self { return id }
        return nil
    }

    /// 是否为外部 MCP 客户端来源。
    public var isExternal: Bool {
        self == .external
    }
}

/// 经 `TokenVault.resolve` 验票后得到的调用者上下文。
public struct CallerContext: Codable, Sendable, Equatable, Hashable {
    /// 验票后确认的调用来源。
    public var source: CallerSource
    /// 父调用 id；外部调用与根调用为 nil。
    public var parentInvocationID: String?
    /// 含调用者自身在内的祖先调用链（不含待调用的下一个目标）；外部调用为空。
    /// `source` 为 `.agent(id)` 时 `path.last` 应等于该 `id`，`RecursionGuard` 的环检测与深度计算依赖该约定。
    public var path: [String]

    /// 创建调用者上下文；默认无父调用且祖先链路为空。Agent 来源调用方需保证 `path.last == source.agentID`。
    public init(source: CallerSource, parentInvocationID: String? = nil, path: [String] = []) {
        self.source = source
        self.parentInvocationID = parentInvocationID
        self.path = path
    }

    /// 外部 MCP 客户端的上下文。
    public static let external = CallerContext(source: .external, parentInvocationID: nil, path: [])

    /// 发起调用的 Agent id；外部 MCP 客户端为 nil。
    public var callingAgentID: String? { source.agentID }
}
