import Foundation
import XCTest
@testable import PolyGateCore
import PolyGateDomain
import PolyGateTestSupport

/// `FakeAgentSession.prompt` 的自定义行为入参。
struct FakePromptContext: Sendable {
    let config: AgentConfig
    let invocationID: String
    let cwd: String
    let prompt: String
    let mcpServers: [MCPServerConfig]
    let sendUpdate: @Sendable (AgentUpdate) async -> Void
    let permissionHandler: @Sendable (String, [PermissionOption], String?) async -> PermissionResolution
    let sendEvent: @Sendable (AgentSessionEvent) async -> Void
    let sendProtocolFrame: @Sendable (ProtocolFrame) async -> Void

    func requestPermission(
        _ title: String,
        _ options: [PermissionOption],
        sessionID: String? = nil
    ) async -> PermissionResolution {
        await permissionHandler(title, options, sessionID)
    }
}

enum FakeBehavior: Sendable {
    /// 流式发回 `prefix + prompt`，stopReason 固定 `end_turn`。
    case echo(prefix: String)
    /// 不发文本，直接返回 `end_turn`。
    case reply
    /// 挂起直到取消/关闭。
    case hang
    /// 自定义行为（嵌套调用、权限等）。
    case custom(@Sendable (FakePromptContext) async throws -> PromptOutcome)
}

actor FakeAgentSession: AgentSession {
    nonisolated let events: AsyncStream<AgentSessionEvent>
    private nonisolated let continuation: AsyncStream<AgentSessionEvent>.Continuation

    let config: AgentConfig
    let invocationID: String
    let cwd: String
    private let behavior: FakeBehavior
    private let supportsHTTP: Bool

    private(set) var recordedMCPServers: [MCPServerConfig] = []
    private(set) var cancelCalled = false
    private(set) var cancelSubagentCalls: [String] = []
    private(set) var forceKillCalled = false
    private(set) var shutdownCalled = false
    private(set) var promptCallCount = 0
    private(set) var respondCalls: [String: PermissionResolution] = [:]

    private var hangContinuation: CheckedContinuation<PromptOutcome, Error>?
    private var permissionContinuations: [String: CheckedContinuation<PermissionResolution, Never>] = [:]
    private var finished = false

    init(config: AgentConfig, invocationID: String, cwd: String, behavior: FakeBehavior, supportsHTTP: Bool) {
        self.config = config
        self.invocationID = invocationID
        self.cwd = cwd
        self.behavior = behavior
        self.supportsHTTP = supportsHTTP
        let (stream, cont) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        self.events = stream
        self.continuation = cont
    }

    func initialize() async throws -> AgentCapabilities {
        AgentCapabilities(protocolVersion: 1, supportsHTTPMCP: supportsHTTP)
    }

    func newSession(cwd: String, mcpServers: [MCPServerConfig]) async throws -> String {
        recordedMCPServers = mcpServers
        return "sess-\(invocationID)"
    }

    func prompt(sessionID: String, text: String) async throws -> PromptOutcome {
        promptCallCount += 1
        // prompt 返回/抛错即本轮结束：结束事件流，协调器可先排空此前所有 update 再做终态迁移
        defer { continuation.finish() }
        switch behavior {
        case .echo(let prefix):
            await emit(.textDelta(prefix + text))
            return PromptOutcome(stopReason: "end_turn")
        case .reply:
            return PromptOutcome(stopReason: "end_turn")
        case .hang:
            return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<PromptOutcome, Error>) in
                if finished {
                    cont.resume(throwing: GatewayError(code: .cancelled, message: "会话已关闭"))
                } else {
                    hangContinuation = cont
                }
            }
        case .custom(let closure):
            let context = FakePromptContext(
                config: config,
                invocationID: invocationID,
                cwd: cwd,
                prompt: text,
                mcpServers: recordedMCPServers,
                sendUpdate: { [weak self] update in
                    await self?.emit(update)
                },
                permissionHandler: { [weak self] title, options, sessionID in
                    guard let self else { return .cancelled }
                    return await self.requestPermission(title: title, options: options, sessionID: sessionID)
                },
                sendEvent: { [weak self] event in
                    await self?.sendEvent(event)
                },
                sendProtocolFrame: { [weak self] frame in
                    await self?.emitProtocolFrame(frame)
                }
            )
            return try await closure(context)
        }
    }

    func respondToPermission(permissionID: String, resolution: PermissionResolution) async {
        respondCalls[permissionID] = resolution
        if let cont = permissionContinuations.removeValue(forKey: permissionID) {
            cont.resume(returning: resolution)
        }
    }

    func cancel(sessionID: String) async {
        cancelCalled = true
        resumeHangWithCancellation()
    }

    func cancelSubagent(sessionID: String) async {
        cancelSubagentCalls.append(sessionID)
    }

    func shutdown() async {
        shutdownCalled = true
        finished = true
        resumeHangWithCancellation()
        for (_, cont) in permissionContinuations {
            cont.resume(returning: .cancelled)
        }
        permissionContinuations.removeAll()
        continuation.finish()
    }

    func forceKill() async {
        forceKillCalled = true
        await shutdown()
    }

    private func resumeHangWithCancellation() {
        if let cont = hangContinuation {
            hangContinuation = nil
            cont.resume(throwing: GatewayError(code: .cancelled, message: "取消"))
        }
    }

    /// 供包装/测试主动注入会话更新（如 observed/currentModel）。
    func sendUpdate(_ update: AgentUpdate) async {
        continuation.yield(.update(update))
    }

    /// 供测试主动注入任意会话事件（子代理更新、权限请求等）。
    func sendEvent(_ event: AgentSessionEvent) async {
        continuation.yield(event)
    }

    private func emit(_ update: AgentUpdate) async {
        continuation.yield(.update(update))
    }

    private func emitProtocolFrame(_ frame: ProtocolFrame) async {
        continuation.yield(.protocolFrame(frame))
    }

    private func requestPermission(
        title: String,
        options: [PermissionOption],
        sessionID: String?
    ) async -> PermissionResolution {
        let permissionID = UUID().uuidString.lowercased()
        return await withCheckedContinuation { (cont: CheckedContinuation<PermissionResolution, Never>) in
            permissionContinuations[permissionID] = cont
            continuation.yield(.permissionRequested(PermissionRequest(
                id: permissionID,
                invocationID: invocationID,
                toolCallTitle: title,
                options: options,
                sessionID: sessionID
            )))
        }
    }
}

struct SetModelCall: Sendable, Equatable {
    let sessionID: String
    let modelID: String
}

/// 一次审批模式切换调用记录。
struct ApprovalModeCall: Sendable, Equatable {
    let sessionID: String
    let selection: ApprovalMode
}

/// 支持 `ModelConfigurableSession` 与 `ApprovalModeConfigurable` 的假会话：委托 `FakeAgentSession` 并记录模型与模式切换调用。
actor ConfigurableFakeSession: AgentSession, ModelConfigurableSession, ApprovalModeConfigurable, AgentObservationProbing {
    let base: FakeAgentSession
    nonisolated let events: AsyncStream<AgentSessionEvent>

    private(set) var setModelCalls: [SetModelCall] = []
    private(set) var enableApprovalModeCalls: [String] = []
    private(set) var approvalModeCalls: [ApprovalModeCall] = []
    private(set) var isWaitingForNewSession = false
    private var nextApprovalModeError: GatewayError?
    private let approvalModeReturnsNil: Bool
    private var holdNextNewSession: Bool
    private var newSessionContinuation: CheckedContinuation<Void, Never>?
    private var nextProbeResult: Result<AgentObservedInfo, GatewayError>?
    private var probeHangs: Bool
    private var probeContinuation: CheckedContinuation<AgentObservedInfo, Error>?

    init(
        base: FakeAgentSession,
        holdNewSession: Bool = false,
        probeResult: Result<AgentObservedInfo, GatewayError>? = nil,
        probeHangs: Bool = false,
        approvalModeError: GatewayError? = nil,
        approvalModeReturnsNil: Bool = false
    ) {
        self.base = base
        self.events = base.events
        self.holdNextNewSession = holdNewSession
        self.nextProbeResult = probeResult
        self.probeHangs = probeHangs
        self.nextApprovalModeError = approvalModeError
        self.approvalModeReturnsNil = approvalModeReturnsNil
    }

    func releaseNewSession() {
        if let cont = newSessionContinuation {
            newSessionContinuation = nil
            cont.resume()
        }
    }

    func initialize() async throws -> AgentCapabilities {
        try await base.initialize()
    }

    func newSession(cwd: String, mcpServers: [MCPServerConfig]) async throws -> String {
        if holdNextNewSession {
            holdNextNewSession = false
            isWaitingForNewSession = true
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                newSessionContinuation = cont
            }
            isWaitingForNewSession = false
        }
        return try await base.newSession(cwd: cwd, mcpServers: mcpServers)
    }

    func prompt(sessionID: String, text: String) async throws -> PromptOutcome {
        try await base.prompt(sessionID: sessionID, text: text)
    }

    func respondToPermission(permissionID: String, resolution: PermissionResolution) async {
        await base.respondToPermission(permissionID: permissionID, resolution: resolution)
    }

    func cancel(sessionID: String) async {
        await base.cancel(sessionID: sessionID)
    }

    func cancelSubagent(sessionID: String) async {
        await base.cancelSubagent(sessionID: sessionID)
    }

    func shutdown() async {
        await base.shutdown()
    }

    func forceKill() async {
        if let cont = probeContinuation {
            probeContinuation = nil
            cont.resume(throwing: GatewayError(code: .cancelled, message: "探测已取消"))
        }
        await base.forceKill()
    }

    func probeObservation() async throws -> AgentObservedInfo {
        if let result = nextProbeResult {
            nextProbeResult = nil
            return try result.get()
        }
        if probeHangs {
            return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<AgentObservedInfo, Error>) in
                probeContinuation = cont
            }
        }
        let info = AgentObservedInfo(
            currentModel: "probed-model",
            models: ["probed-model", "probed-alt"],
            modelOptions: [
                ModelInfo(id: "probed-model", name: "Probed Model", contextLimit: 200_000),
                ModelInfo(id: "probed-alt", name: "Probed Alt"),
            ]
        )
        return info
    }

    func setSessionModel(sessionID: String, modelID: String) async throws {
        setModelCalls.append(SetModelCall(sessionID: sessionID, modelID: modelID))
        await base.sendUpdate(.observed(AgentObservedInfo(currentModel: modelID)))
    }

    func applyApprovalMode(sessionID: String, selection: ApprovalMode) async throws -> String? {
        switch selection {
        case .agentDefault:
            return nil
        case .manual, .mode:
            break
        }
        if let error = nextApprovalModeError {
            nextApprovalModeError = nil
            throw error
        }
        enableApprovalModeCalls.append(sessionID)
        approvalModeCalls.append(ApprovalModeCall(sessionID: sessionID, selection: selection))
        if approvalModeReturnsNil {
            return nil
        }
        switch selection {
        case .manual:
            await base.sendUpdate(.observed(AgentObservedInfo(
                modes: ["default", "auto"],
                modeOptions: [
                    ApprovalModeOption(id: "default", name: "Default"),
                    ApprovalModeOption(id: "auto", name: "Auto")
                ],
                currentMode: "default"
            )))
            return "default"
        case .mode(let modeID):
            await base.sendUpdate(.observed(AgentObservedInfo(
                modes: [modeID, "default", "auto"],
                modeOptions: [
                    ApprovalModeOption(id: modeID, name: nil),
                    ApprovalModeOption(id: "default", name: "Default"),
                    ApprovalModeOption(id: "auto", name: "Auto")
                ],
                currentMode: modeID
            )))
            return modeID
        case .agentDefault:
            return nil
        }
    }
}

actor FakeSessionFactory: AgentSessionFactory {
    private var behaviors: [String: FakeBehavior]
    private var supportsHTTP: Bool
    private var supportsModelConfig: Bool
    private var supportsPermissionMode: Bool
    private var nextApprovalModeError: GatewayError?
    private let approvalModeReturnsNil: Bool
    private var shouldHoldNextNewSession = false
    private var nextProbeResult: Result<AgentObservedInfo, GatewayError>?
    private var nextProbeHangs = false
    private(set) var created: [FakeAgentSession] = []
    private(set) var sessionsByInvocation: [String: FakeAgentSession] = [:]
    private(set) var configurableSessions: [String: ConfigurableFakeSession] = [:]

    init(
        behaviors: [String: FakeBehavior],
        supportsHTTP: Bool = true,
        supportsModelConfig: Bool = false,
        supportsPermissionMode: Bool = false,
        approvalModeReturnsNil: Bool = false
    ) {
        self.behaviors = behaviors
        self.supportsHTTP = supportsHTTP
        self.supportsModelConfig = supportsModelConfig
        self.supportsPermissionMode = supportsPermissionMode
        self.approvalModeReturnsNil = approvalModeReturnsNil
    }

    func setBehavior(_ behavior: FakeBehavior, for agentID: String) {
        behaviors[agentID] = behavior
    }

    func makeSession(config: AgentConfig, cwd: String, invocationID: String) async throws -> any AgentSession {
        let session = FakeAgentSession(
            config: config,
            invocationID: invocationID,
            cwd: cwd,
            behavior: behaviors[config.id] ?? .reply,
            supportsHTTP: supportsHTTP
        )
        created.append(session)
        sessionsByInvocation[invocationID] = session
        if supportsModelConfig || supportsPermissionMode {
            let shouldHold = shouldHoldNextNewSession
            shouldHoldNextNewSession = false
            let probeResult = nextProbeResult
            let probeHangs = nextProbeHangs
            nextProbeResult = nil
            nextProbeHangs = false
            let approvalModeError = nextApprovalModeError
            nextApprovalModeError = nil
            let wrapped = ConfigurableFakeSession(
                base: session,
                holdNewSession: shouldHold,
                probeResult: probeResult,
                probeHangs: probeHangs,
                approvalModeError: approvalModeError,
                approvalModeReturnsNil: approvalModeReturnsNil
            )
            configurableSessions[invocationID] = wrapped
            return wrapped
        }
        return session
    }

    func configurableSession(forInvocation id: String) -> ConfigurableFakeSession? {
        configurableSessions[id]
    }

    func holdNextNewSession() {
        shouldHoldNextNewSession = true
    }

    func setNextProbeResult(_ result: Result<AgentObservedInfo, GatewayError>) {
        nextProbeResult = result
    }

    func setProbeHangs(_ hangs: Bool) {
        nextProbeHangs = hangs
    }

    func failNextApprovalMode(_ error: GatewayError) {
        nextApprovalModeError = error
    }

    func session(forInvocation id: String) -> FakeAgentSession? {
        sessionsByInvocation[id]
    }

    func lastSession() -> FakeAgentSession? {
        created.last
    }
}

/// 线程安全的引用箱，供自定义行为闭包读取稍后构造的 `InvokeAgent` / `TokenVault`。
final class WorldBox: @unchecked Sendable {
    private let lock = NSLock()
    private var invokeAgent: InvokeAgent?
    private var vault: TokenVault?

    func set(invokeAgent: InvokeAgent, vault: TokenVault) {
        lock.lock()
        defer { lock.unlock() }
        self.invokeAgent = invokeAgent
        self.vault = vault
    }

    func get() -> (invokeAgent: InvokeAgent, vault: TokenVault)? {
        lock.lock()
        defer { lock.unlock() }
        guard let invokeAgent, let vault else { return nil }
        return (invokeAgent, vault)
    }
}

/// 线程安全的泛型值箱（测试用）。
final class ValueBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> T? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// 线程安全的字符串捕获箱。
final class CaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func set(_ value: String, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        values[key] = value
    }

    func get(_ key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[key]
    }
}

/// 组装真实 Core 组件 + 假 Registry/Session 的测试装置。
final class CoreHarness: @unchecked Sendable {
    let limits: GatewayLimits
    let registry: FakeAgentRegistry
    let factory: FakeSessionFactory
    let vault = TokenVault()
    let bus: EventBus
    let broker: PermissionBroker
    let endpoint = GatewayEndpoint(port: 7432)
    let history: FakeCallHistoryStore
    let coordinator: InvocationCoordinator
    let invokeAgent: InvokeAgent
    let world = WorldBox()

    static let ingressToken = "test-ingress-token"

    init(
        agents: [AgentConfig],
        behaviors: [String: FakeBehavior],
        limits: GatewayLimits = GatewayLimits(),
        supportsHTTP: Bool = true,
        supportsModelConfig: Bool = false,
        supportsPermissionMode: Bool = false,
        approvalModeReturnsNil: Bool = false,
        eventPublisherFactory: ((EventBus) -> any EventPublishing)? = nil,
        history: FakeCallHistoryStore = FakeCallHistoryStore()
    ) async {
        self.limits = limits
        let registry = FakeAgentRegistry(agents)
        let factory = FakeSessionFactory(
            behaviors: behaviors,
            supportsHTTP: supportsHTTP,
            supportsModelConfig: supportsModelConfig,
            supportsPermissionMode: supportsPermissionMode,
            approvalModeReturnsNil: approvalModeReturnsNil
        )
        let bus = EventBus(historyLimit: limits.eventHistoryLimit)
        let publisher: any EventPublishing = eventPublisherFactory?(bus) ?? bus
        let broker = PermissionBroker(timeout: limits.permissionTimeout)
        let coordinator = InvocationCoordinator(
            limits: limits,
            registry: registry,
            sessionFactory: factory,
            tokenVault: vault,
            events: publisher,
            permissions: broker,
            endpoint: endpoint,
            history: history
        )
        let invokeAgent = InvokeAgent(registry: registry, coordinator: coordinator, limits: limits)
        self.registry = registry
        self.factory = factory
        self.bus = bus
        self.broker = broker
        self.history = history
        self.coordinator = coordinator
        self.invokeAgent = invokeAgent
        await vault.addIngressToken(Self.ingressToken)
        world.set(invokeAgent: invokeAgent, vault: vault)
    }

    func waitUntil(
        timeout: Duration = .seconds(4),
        _ condition: @Sendable () async -> Bool
    ) async throws {
        if !(await pollUntil(timeout: timeout, interval: .milliseconds(8), condition)) {
            XCTFail("等待条件超时")
        }
    }

    func events() async -> [PipelineEvent] {
        await bus.snapshot().events
    }

    func resolvePermission(optionId: String) async throws {
        let permissionBox = ValueBox<String>()
        try await waitUntil {
            let events = await self.events()
            if let permissionID = events.compactMap({ event -> String? in
                if case .permissionRequested(let req) = event.payload { return req.id }
                return nil
            }).last {
                permissionBox.set(permissionID)
                return true
            }
            return false
        }
        let id = try XCTUnwrap(permissionBox.get())
        await broker.resolve(permissionID: id, resolution: .selected(optionId))
    }
}

func mcpAuthorizationToken(from servers: [MCPServerConfig]) -> String? {
    guard let server = servers.first(where: { $0.name == "polygate" }) else { return nil }
    guard let header = server.headers["Authorization"], header.hasPrefix("Bearer ") else { return nil }
    return String(header.dropFirst("Bearer ".count))
}
