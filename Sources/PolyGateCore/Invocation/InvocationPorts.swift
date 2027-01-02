import Foundation
import PolyGateDomain

/// 调用取消端口：UI 与 MCP 等外部入口共享的最小取消契约。
public protocol InvocationCancelling: Sendable {
    /// 请求取消指定调用。
    func cancel(invocationID: String) async
}

/// 调用用例依赖的协调器端口（Core 内部）：名额预占、调用生命周期、取消与快照读取。
protocol InvocationCoordinating: Sendable, InvocationCancelling {
    /// 原子预占一个并发名额；满载时抛 `.busy`。
    func reserveSlot() async throws -> ReservationTicket
    /// 释放尚未被 `start` 消费的预占票据。
    func releaseReservation(_ ticket: ReservationTicket) async
    /// 消费预占票据、创建调用记录并异步启动执行，返回 invocationID。
    /// 缺少票据或票据无效/已被消费时抛 `.busy`。
    func start(_ request: InvocationRequest) async throws -> String
    /// 等待调用进入终态并返回结果。
    func waitForResult(invocationID: String) async throws -> AgentCallResult
    /// 读取调用快照（不存在时返回 nil）。
    func snapshot(invocationID: String) async -> InvocationSnapshot?
    /// 指定调用是否仍可交互：在活动集合中、未进入终态且未处于取消/收尾流程。
    func isActiveInvocation(_ id: String) async -> Bool
    /// 当前活动调用数、预占数与运行时切换/排空闸门是否阻止新准入。
    func concurrencyUsage() async -> (active: Int, reserved: Int, admissionBlocked: Bool)
}

/// MCP 等适配器使用的调用入口端口：执行调用、预检与观察默认模型。
public protocol AgentInvoking: Sendable {
    /// 执行调用命令。
    func call(_ command: InvokeAgentCommand) async throws -> AgentCallResult
    /// 执行调用命令，并在调用记录创建后回调 invocationID。
    func call(
        _ command: InvokeAgentCommand,
        onStarted: @escaping @Sendable (String) async -> Void
    ) async throws -> AgentCallResult
    /// 执行无副作用预检。
    func precheck(_ command: InvokeAgentCommand) async -> InvokePrecheckReport
}

/// MCP 等适配器使用的调用观察端口：查询 Agent 默认观测信息与请求取消。
public protocol InvocationObserving: Sendable, InvocationCancelling {
    /// 读取指定 Agent 最近观测到的默认模型/模式信息。
    func observedInfo(agentID: String) async -> AgentObservedInfo?
}

extension InvocationCoordinator: InvocationCoordinating, InvocationObserving {}
extension InvokeAgent: AgentInvoking {}
