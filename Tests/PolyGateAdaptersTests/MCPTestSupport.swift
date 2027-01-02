import Foundation
import MCP
import XCTest
@testable import PolyGateAdapters
@testable import PolyGateCore
import PolyGateDomain
import PolyGateTestSupport

/// 进程内测试用 Agent 会话（仅用于 MCP/协调器单元测试，不是 ACP Agent）。
actor ScriptedSession: AgentSession {
    enum Behavior: Sendable {
        case echo(prefix: String)
        case empty
        case big(total: Int)
        case hang
        case fail(GatewayError)
    }

    nonisolated let events: AsyncStream<AgentSessionEvent>
    private nonisolated let continuation: AsyncStream<AgentSessionEvent>.Continuation

    let config: AgentConfig
    let invocationID: String
    private let behavior: Behavior

    private(set) var cancelCalled = false
    private var hangContinuation: CheckedContinuation<PromptOutcome, Error>?
    private var finished = false

    init(config: AgentConfig, invocationID: String, behavior: Behavior) {
        self.config = config
        self.invocationID = invocationID
        self.behavior = behavior
        let (stream, cont) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        self.events = stream
        self.continuation = cont
    }

    func initialize() async throws -> AgentCapabilities {
        AgentCapabilities(protocolVersion: 1, supportsHTTPMCP: true)
    }

    func newSession(cwd: String, mcpServers: [MCPServerConfig]) async throws -> String {
        return "sess-\(invocationID)"
    }

    func prompt(sessionID: String, text: String) async throws -> PromptOutcome {
        defer { continuation.finish() }
        switch behavior {
        case .echo(let prefix):
            continuation.yield(.update(.textDelta(prefix + text)))
            return PromptOutcome(stopReason: "end_turn")
        case .empty:
            return PromptOutcome(stopReason: "end_turn")
        case .big(let total):
            var remaining = total
            while remaining > 0 {
                let count = min(remaining, 8_000)
                continuation.yield(.update(.textDelta(String(repeating: "z", count: count))))
                remaining -= count
            }
            return PromptOutcome(stopReason: "end_turn")
        case .hang:
            return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<PromptOutcome, Error>) in
                if finished {
                    cont.resume(throwing: GatewayError(code: .cancelled, message: "会话已关闭"))
                } else {
                    hangContinuation = cont
                }
            }
        case .fail(let error):
            throw error
        }
    }

    func respondToPermission(permissionID: String, resolution: PermissionResolution) async {}

    func cancel(sessionID: String) async {
        cancelCalled = true
        resumeHang()
    }

    func cancelSubagent(sessionID: String) async {}

    func shutdown() async {
        finished = true
        resumeHang()
        continuation.finish()
    }

    func forceKill() async {
        await shutdown()
    }

    private func resumeHang() {
        if let cont = hangContinuation {
            hangContinuation = nil
            cont.resume(throwing: GatewayError(code: .cancelled, message: "取消"))
        }
    }
}

actor ScriptedSessionFactory: AgentSessionFactory {
    private let behaviors: [String: ScriptedSession.Behavior]
    private(set) var sessions: [ScriptedSession] = []

    init(behaviors: [String: ScriptedSession.Behavior]) {
        self.behaviors = behaviors
    }

    func makeSession(config: AgentConfig, cwd: String, invocationID: String) async throws -> any AgentSession {
        let session = ScriptedSession(
            config: config,
            invocationID: invocationID,
            behavior: behaviors[config.id] ?? .empty
        )
        sessions.append(session)
        return session
    }
}

/// 启动真实 GatewayHost（端口 0）+ 真实 MCP SDK 会话，供 MCPServerTests 使用。
struct MCPHarness {
    let port: Int
    let ingressToken: String
    let registry: FakeAgentRegistry
    let vault: TokenVault
    let events: EventBus
    let coordinator: InvocationCoordinator
    let factory: ScriptedSessionFactory
    let mcpHost: MCPServerHost
    let gateway: GatewayHost

    static func start(
        agents: [AgentConfig],
        behaviors: [String: ScriptedSession.Behavior],
        limits: GatewayLimits = .default,
        ingressToken: String = "static-ingress-token"
    ) async throws -> MCPHarness {
        let registry = FakeAgentRegistry(agents)
        let factory = ScriptedSessionFactory(behaviors: behaviors)
        let vault = TokenVault()
        await vault.addIngressToken(ingressToken)
        let events = EventBus(historyLimit: limits.eventHistoryLimit)
        let endpoint = GatewayEndpoint()
        let broker = PermissionBroker(timeout: limits.permissionTimeout)
        let coordinator = InvocationCoordinator(
            limits: limits,
            registry: registry,
            sessionFactory: factory,
            tokenVault: vault,
            events: events,
            permissions: broker,
            endpoint: endpoint,
            history: FakeCallHistoryStore()
        )
        let invokeAgent = InvokeAgent(registry: registry, coordinator: coordinator, limits: limits)
        let mcpHost = MCPServerHost(invokeAgent: invokeAgent, registry: registry, coordinator: coordinator, events: events)
        let authenticator = IngressAuthenticator(tokenVault: vault)
        let gateway = GatewayHost(
            mcpHost: mcpHost,
            authenticator: authenticator,
            endpoint: endpoint,
            events: events
        )
        let port = try await gateway.start(port: 0)
        return MCPHarness(
            port: port,
            ingressToken: ingressToken,
            registry: registry,
            vault: vault,
            events: events,
            coordinator: coordinator,
            factory: factory,
            mcpHost: mcpHost,
            gateway: gateway
        )
    }

    func stop() async {
        await gateway.stop()
    }

    func newClient(token: String) -> (client: Client, transport: HTTPClientTransport) {
        let transport = HTTPClientTransport(
            endpoint: URL(string: "http://127.0.0.1:\(port)/mcp")!,
            streaming: true,
            requestModifier: { request in
                var modified = request
                modified.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                return modified
            }
        )
        let client = Client(name: "PolyGateTests", version: "0.1.0")
        return (client, transport)
    }

    func rawRequest(
        method: String,
        path: String = "/mcp",
        headers: [String: String] = [:],
        body: Data? = nil
    ) async throws -> (status: Int, headers: HTTPURLResponse, data: Data) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        }
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as! HTTPURLResponse
        return (http.statusCode, http, data)
    }

    func waitUntil(
        timeout: Duration = .seconds(5),
        _ condition: @Sendable () async -> Bool
    ) async throws {
        if !(await pollUntil(timeout: timeout, interval: .milliseconds(15), condition)) {
            XCTFail("等待条件超时")
        }
    }
}

func textOf(_ content: [Tool.Content]) -> String {
    var result = ""
    for item in content {
        if case .text(let text, _, _) = item {
            result += text
        }
    }
    return result
}

func jsonObject(from value: Value) throws -> [String: Any] {
    let data = try JSONEncoder().encode(value)
    let object = try JSONSerialization.jsonObject(with: data)
    return try XCTUnwrap(object as? [String: Any])
}
