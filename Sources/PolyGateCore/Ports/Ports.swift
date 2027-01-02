import Foundation
import PolyGateDomain

/// Agent 仓库在增删改与持久化时的错误分类。
public enum AgentRegistryError: Error, Equatable, Sendable, LocalizedError {
    /// 指定 id 的 Agent 不存在（关联值为 id）。
    case notFound(String)
    /// 新增时 id 已存在（关联值为重复的 id）。
    case duplicateID(String)
    /// 待写入的 Agent 配置字段非法（关联值为原因）。
    case invalid(String)
    /// 编码或写入 `agents.json` 失败（关联值为底层原因描述）。
    case persistence(String)

    /// 面向用户的中文错误描述。
    public var errorDescription: String? {
        switch self {
        case .notFound(let id): return "未找到 Agent：\(id)"
        case .duplicateID(let id): return "Agent id 已存在：\(id)"
        case .invalid(let reason): return reason
        case .persistence(let reason): return "agents.json 写入失败：\(reason)"
        }
    }
}

/// Agent 配置仓库（Repository 端口）。由 JSON 文件适配器或测试假实现提供。
public protocol AgentRegistry: Sendable {
    /// 返回当前全部 Agent 配置的快照。
    func all() async -> [AgentConfig]
    /// 按 id 查找 Agent 配置；不存在时返回 nil。
    func find(id: String) async -> AgentConfig?
    /// 新增 Agent 配置并持久化；id 重复、校验失败或写入失败时抛出错误。
    func add(_ config: AgentConfig) async throws
    /// 更新已存在的 Agent 配置并持久化；配置不存在、校验失败或写入失败时抛出错误。
    func update(_ config: AgentConfig) async throws
    /// 原子切换指定 Agent 的启用状态并持久化，避免以渲染快照覆盖期间发生的其他字段修改。
    /// - Parameters:
    ///   - id: 目标 Agent id。
    ///   - enabled: 新的启用状态。
    /// - Returns: 更新后的 Agent 配置。
    /// - Throws: Agent 不存在、校验失败或写入失败时抛出 `AgentRegistryError`。
    @discardableResult
    func setEnabled(id: String, enabled: Bool) async throws -> AgentConfig
    /// 删除指定 id 的 Agent 配置并持久化；配置不存在或写入失败时抛出错误。
    func remove(id: String) async throws
    /// 从磁盘重新读取 Agent 配置；内容与内存配置不同时更新并返回 true，否则返回 false。
    /// - Throws: 读取、解析或校验失败时抛出。
    func reloadFromDisk() async throws -> Bool
}

/// 单个 ACP Agent 会话（actor）。每次调用通过 `AgentSessionFactory` 创建独立实例。
public protocol AgentSession: Actor {
    /// 事件流：流式更新与权限请求。
    nonisolated var events: AsyncStream<AgentSessionEvent> { get }

    /// 执行 ACP `initialize` 握手并返回协商后的能力。
    /// - Throws: 握手失败、超时或子进程提前退出时抛出。
    func initialize() async throws -> AgentCapabilities
    /// 创建新的 ACP 会话，注入 `cwd` 与 MCP server 配置。
    /// - Parameters:
    ///   - cwd: 会话工作目录。
    ///   - mcpServers: 要注入到会话的 MCP server 配置列表。
    /// - Returns: 新建会话的 id。
    /// - Throws: 会话创建失败或子进程通信失败时抛出。
    func newSession(cwd: String, mcpServers: [MCPServerConfig]) async throws -> String
    /// 向指定会话发送 prompt，并等待该轮交互的最终结果。
    /// - Parameters:
    ///   - sessionID: `newSession` 返回的会话 id。
    ///   - text: 提示文本。
    /// - Returns: 本次 prompt 的结果与状态。
    /// - Throws: 会话不存在、进程退出或协议错误时抛出。
    func prompt(sessionID: String, text: String) async throws -> PromptOutcome
    /// 把权限选择精确回传为 ACP `session/request_permission` 的响应。
    func respondToPermission(permissionID: String, resolution: PermissionResolution) async
    /// 发送 ACP `session/cancel` 通知（不阻塞等待进程收尾）。
    func cancel(sessionID: String) async
    /// 仅向指定子会话发送 `session/cancel` 通知；不改变根调用取消状态。
    func cancelSubagent(sessionID: String) async
    /// 关闭序列：等待收尾 → stdin.close → terminate → kill。
    func shutdown() async
    /// App 退出兜底：直接强制结束子进程。
    func forceKill() async
}

/// 可选能力：在 `session/new` 之后切换当前会话模型（如 ACP `session/set_config_option`）。
public protocol ModelConfigurableSession: Sendable {
    /// 切换指定会话当前使用的模型。
    /// - Parameters:
    ///   - sessionID: 目标会话 id。
    ///   - modelID: 期望切换到的模型 id。
    /// - Throws: 会话不支持该模型或协议调用失败时抛出。
    func setSessionModel(sessionID: String, modelID: String) async throws
}

/// 可选：会话支持在 `session/new` 之后按选择切换审批/权限模式。
public protocol ApprovalModeConfigurable: Sendable {
    /// 按选择切换当前会话模式并返回实际生效的模式 id。
    ///
    /// `.agentDefault` 不发送 ACP 请求并返回 nil；`.manual` 切换到策略表指定的手动审批模式；
    /// `.mode(id)` 切换到 Agent 上报的指定模式。
    /// - Parameters:
    ///   - sessionID: 目标会话 id。
    ///   - selection: 审批模式选择。
    /// - Returns: 实际生效的模式 id；`.agentDefault` 返回 nil。
    /// - Throws: 模式缺失或切换失败时抛出 `GatewayError(.permissionModeUnavailable, ...)`。
    func applyApprovalMode(sessionID: String, selection: ApprovalMode) async throws -> String?
}

/// 可选能力：仅建立会话探测能力/模型列表（initialize + session/new，不发送 prompt）。
public protocol AgentObservationProbing: Sendable {
    /// 仅建立握手与会话探测能力/模型列表，不发送 prompt。
    /// - Returns: 观测到的能力与模型信息。
    /// - Throws: 目标无法启动或握手失败时抛出。
    func probeObservation() async throws -> AgentObservedInfo
}

/// 可选能力：把协议帧直接通过回调上报（不依赖可能提前结束的事件流）。
public protocol ProtocolFrameReporting: Sendable {
    /// 安装协议帧回调，之后收到的原始协议帧通过该回调异步上报。
    /// - Parameter handler: 每收到一帧时调用的处理器。
    func setProtocolFrameHandler(_ handler: @escaping @Sendable (ProtocolFrame) async -> Void) async
}

/// 网关 token 验票结果；`failureMessage` 非空表示请求本身失败（网络错误等）。
public struct GatewayProbeOutcome: Sendable {
    /// HTTP 状态码；网络失败时为 `nil`。
    public let statusCode: Int?
    /// 响应体前 240 字节文本，或网络错误的描述。
    public let body: String
    /// 网络/请求失败描述；成功收到 HTTP 响应时为 `nil`。
    public let failureMessage: String?

    /// 构造验票结果。
    public init(statusCode: Int?, body: String, failureMessage: String?) {
        self.statusCode = statusCode
        self.body = body
        self.failureMessage = failureMessage
    }
}

/// 网关验票端口：对本地 `/mcp` 发送 initialize 并回收临时会话。
public protocol GatewayProbing: Sendable {
    /// 用指定凭据向 `/mcp` 发送 initialize；失败信息通过返回值表达而不抛出。
    func probe(token: String, url: URL) async -> GatewayProbeOutcome
}

/// 为一次调用创建新的 Agent 会话（不复用进程）。
public protocol AgentSessionFactory: Sendable {
    /// 创建并启动一个全新的 ACP 会话（新进程，不复用），成功启动后才返回。
    /// - Parameters:
    ///   - config: 目标 Agent 的启动配置。
    ///   - cwd: 会话工作目录。
    ///   - invocationID: 本次调用的唯一标识，用于隔离权限等跨会话状态。
    /// - Returns: 已启动但尚未 initialize 的会话实例。
    /// - Throws: 子进程启动失败时抛出。
    func makeSession(config: AgentConfig, cwd: String, invocationID: String) async throws -> any AgentSession
}

/// 事件发布端口（Observer 的被观察者）。
public protocol EventPublishing: Sendable {
    /// 广播一个事件；实现应保证发布的 sequence 单调递增。
    /// - Parameter payload: 事件负载。
    func publish(_ payload: PipelineEventPayload) async
}

/// 事件订阅端口（Observer 的订阅端）：消费方只依赖此协议，不依赖具体事件总线实现。
public protocol EventSubscribing: Sendable {
    /// 原子地取历史快照并注册实时流。
    func subscribe() async -> EventSubscription
}

/// 凭据仓库的共享默认值。
public enum TokenVaultDefaults {
    /// 内存审计记录默认上限。
    public static let auditLimit = 200
}

/// 凭据仓库端口：铸造/撤销短期调用 token 并维护审计记录。
public protocol TokenVaulting: Sendable {
    /// 为一次调用生成新的短期 token；同一调用重新生成时旧 token 立即失效。
    func mintShortLived(invocationID: String, agentID: String, path: [String]) async -> String
    /// 调用进入终态时撤销其短期 token。
    func revoke(invocationID: String) async
    /// 撤销全部短期 token（保留审计记录并标记撤销时间），用于关闭/重启时清空凭证。
    func revokeAll() async
    /// 按调用 id 查询审计记录。
    func auditRecord(invocationID: String) async -> TokenAuditRecord?
    /// 返回全部审计记录。
    func allAuditRecords() async -> [TokenAuditRecord]
    /// 按上限淘汰最老的已撤销记录；返回被淘汰的记录 id。
    func enforceAuditLimit(_ limit: Int) async -> [String]
    /// 按原始 token 值解析调用者上下文。
    func resolveToken(_ token: String) async -> CallerContext?
}

/// 权限解决端口。
public protocol PermissionResolving: Sendable {
    /// 挂起等待指定权限请求被解决；超时或取消时以 `.cancelled` 返回。
    /// - Parameter request: 权限请求（包含 id、所属调用与可选项）。
    /// - Returns: 最终采用的权限解决结果。
    func request(_ request: PermissionRequest) async -> PermissionResolution
    /// 以外部选择解决指定 permission id 的等待；等待尚未注册时实现必须暂存结果供随后同 id 的 `request` 取用，
    /// 但某 permission id 的等待一旦已解决/超时/取消，迟到的 resolve 必须为空操作，不得写入暂存缓存。
    /// - Parameters:
    ///   - permissionID: 权限请求 id。
    ///   - resolution: 外部给出的解决结果。
    func resolve(permissionID: String, resolution: PermissionResolution) async
    /// 取消某次调用全部待处理权限等待，以 `.cancelled` 唤醒它们。
    /// - Parameter invocationID: 调用的唯一标识。
    func cancel(invocationID: String) async
}

/// 网关启动失败的可读分类（UI 据此显示红色状态与持久横幅）。
public enum GatewayStartError: Error, LocalizedError, Equatable, Sendable {
    /// 请求监听的端口已被占用。
    case portInUse(port: Int)
    /// 其他启动失败原因（如网关已在运行或底层主机启动失败）。
    case failed(reason: String)

    /// 本地化错误描述：端口冲突附带端口号，其余情况直接返回原因文本。
    public var errorDescription: String? {
        switch self {
        case .portInUse(let port):
            return "端口 \(port) 已被占用"
        case .failed(let reason):
            return reason
        }
    }
}

/// 网关生命周期端口（由 Adapters 的 `GatewayHost` 实现）。
public protocol GatewayControlling: Sendable {
    /// 启动 HTTP 主机并返回实际绑定端口；`port == 0` 时由系统分配。
    func start(port: Int) async throws -> Int
    /// 停止 HTTP 主机并释放监听端口；未运行时为空操作。
    func stop() async
    /// 当前实际监听端口；未启动时为 nil。
    func currentPort() async -> Int?
}

/// 配置保存端口（由 Adapters 的 `ConfigStore` 实现）。
public protocol GatewayConfigurationProviding: Sendable {
    /// 原子保存网关配置。
    /// - Parameter config: 要写入的配置。
    /// - Throws: 编码或落盘失败时抛出。
    func saveConfiguration(_ config: GatewayConfig) throws
}

/// MCP 端点定位端口：为支持 HTTP MCP 的 Agent 提供注入 URL。
public protocol MCPEndpointLocating: Sendable {
    /// 注入到 ACP `session/new` 的 MCP server URL；未启动时为 nil。
    func mcpURLString() async -> String?
}

/// 网关端点控制端口：启动/停止时回填或清除实际监听端口。
public protocol GatewayEndpointControlling: MCPEndpointLocating {
    /// 记录实际监听端口；非正数等同清除（视为未启动）。
    func setPort(_ port: Int) async
    /// 清除当前监听端口，表示网关已停止。
    func clear() async
    /// 当前实际监听端口；未启动时为 nil。
    func currentPort() async -> Int?
}

/// 当前 HTTP 入口的实际监听地址（端口 0 绑定后回填）。
public actor GatewayEndpoint: GatewayEndpointControlling {
    /// 默认监听主机；与 GatewayHost 绑定地址共享的单一事实源。
    public static let defaultHost = "127.0.0.1"
    /// 默认 MCP 路由路径；与 GatewayHost 路由共享的单一事实源。
    public static let defaultPath = "/mcp"

    private var port: Int?
    private let host: String
    private let path: String

    /// 创建端点；`port` 为 nil 或非正数时视为尚未启动。
    /// - Parameters:
    ///   - port: 初始端口。
    ///   - host: MCP URL 主机名；默认 `defaultHost`。
    ///   - path: MCP URL 路径；默认 `defaultPath`，缺少前导 `/` 时自动补上。
    public init(
        port: Int? = nil,
        host: String = GatewayEndpoint.defaultHost,
        path: String = GatewayEndpoint.defaultPath
    ) {
        self.port = port.flatMap { $0 > 0 ? $0 : nil }
        self.host = host
        self.path = path.hasPrefix("/") ? path : "/" + path
    }

    /// 按主机、端口与路径拼出 MCP URL；端口非正数或主机为空时返回 `nil`，供实例与 UI 展示层复用同一构造规则。
    /// 主机含 `:`（IPv6）且未加方括号时自动补齐方括号。
    public nonisolated static func urlString(
        port: Int,
        host: String = GatewayEndpoint.defaultHost,
        path: String = GatewayEndpoint.defaultPath
    ) -> String? {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard port > 0, !trimmedHost.isEmpty else { return nil }
        let normalizedPath = path.hasPrefix("/") ? path : "/" + path
        let normalizedHost = trimmedHost.contains(":") && !trimmedHost.hasPrefix("[")
            ? "[\(trimmedHost)]"
            : trimmedHost
        return "http://\(normalizedHost):\(port)\(normalizedPath)"
    }

    /// 记录实际监听端口；非正数等同清除（视为未启动）。
    public func setPort(_ port: Int) {
        self.port = port > 0 ? port : nil
    }

    /// 清除当前监听端口，表示网关已停止。
    public func clear() {
        port = nil
    }

    /// 当前实际监听端口；未启动时为 nil。
    public func currentPort() -> Int? {
        port
    }

    /// 注入到 ACP `session/new` 的 MCP server URL；未启动时为 nil。
    public func mcpURLString() -> String? {
        guard let port, port > 0 else { return nil }
        return Self.urlString(port: port, host: host, path: path)
    }
}
