import Foundation
import PolyGateCore
import PolyGateDomain

/// 装配好的运行时依赖（由 Composition Root 构造后安装到 `AppModel`）。
public struct AppRuntime: Sendable {
    /// 事件订阅端口；`AppModel` 通过它接收管道状态与实时流。
    public let eventBus: any EventSubscribing
    /// 调用协调器：负责取消、清除、模型切换与 Agent 观测探测。
    public let coordinator: InvocationCoordinator
    /// Agent 配置注册表（读写 agents 文件）。
    public let registry: any AgentRegistry
    /// 权限请求代理；界面据此回复 ACP 会话的权限请求。
    public let permissionBroker: PermissionBroker
    /// MCP 网关控制器；负责本地 HTTP 网关的启停。
    public let gateway: any GatewayControlling
    /// 调用入口：执行预检与真实发起调用。
    public let invokeAgent: InvokeAgent
    /// 网关 token 验票端口；UI 不直接发起 HTTP 请求。
    public let gatewayProbe: any GatewayProbing
    /// Token 审计库；保存并查询 ingress / 短期 token 记录。
    public let tokenVault: any TokenVaulting
    /// 调用历史读取端口；界面据此加载与刷新历史记录。
    public let history: any CallHistoryReading
    /// 网关限额（并发、超时等）。
    public let limits: GatewayLimits
    /// 当前网关配置（端口、ingressToken 等）；「保存并启动」会替换该值。
    public var config: GatewayConfig

    /// 装配全部运行时依赖；`limits` 默认取 `GatewayLimits.default`。
    public init(
        eventBus: any EventSubscribing,
        coordinator: InvocationCoordinator,
        registry: any AgentRegistry,
        permissionBroker: PermissionBroker,
        gateway: any GatewayControlling,
        invokeAgent: InvokeAgent,
        gatewayProbe: any GatewayProbing,
        tokenVault: any TokenVaulting,
        history: any CallHistoryReading,
        limits: GatewayLimits = .default,
        config: GatewayConfig
    ) {
        self.eventBus = eventBus
        self.coordinator = coordinator
        self.registry = registry
        self.permissionBroker = permissionBroker
        self.gateway = gateway
        self.invokeAgent = invokeAgent
        self.gatewayProbe = gatewayProbe
        self.tokenVault = tokenVault
        self.history = history
        self.limits = limits
        self.config = config
    }
}
