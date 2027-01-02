import Foundation
import MCP
import XCTest
@testable import PolyGateAdapters
@testable import PolyGateCore
import PolyGateDomain
import PolyGateTestSupport

/// 端到端测试：真实 `GatewayHost`（端口 0）+ 真实 MCP Swift SDK 客户端 + 真实 ACP Agent（claude-agent-acp）；
/// 真实 Agent 用例默认跳过，仅在设置 `POLYGATE_RUN_REAL_AGENT_TESTS=1` 时运行。
/// 不内置任何假 Agent；缺真实 Agent 时测试显式 skip。
final class GatewayE2ETests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for url in tempDirectories {
            try? FileManager.default.removeItem(at: url)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    private func makeTempDataDir() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-e2e-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirectories.append(url)
        return url
    }

    private struct Stack {
        let config: GatewayConfig
        let registry: JSONAgentRegistry
        let vault: TokenVault
        let events: EventBus
        let coordinator: InvocationCoordinator
        let mcpHost: MCPServerHost
        let gateway: GatewayHost
        let port: Int

        func client(token: String) -> (client: Client, transport: HTTPClientTransport) {
            let transport = HTTPClientTransport(
                endpoint: URL(string: "http://127.0.0.1:\(port)/mcp")!,
                streaming: true,
                requestModifier: { request in
                    var modified = request
                    modified.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    return modified
                }
            )
            let client = Client(name: "PolyGateE2ETests", version: "0.1.0")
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
            request.timeoutInterval = 15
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

        func callTool(
            _ client: Client,
            _ name: String,
            _ arguments: [String: Value]?
        ) async throws -> (content: [Tool.Content], isError: Bool?) {
            try await client.callTool(name: name, arguments: arguments)
        }

        func text(of content: [Tool.Content]) -> String {
            var result = ""
            for item in content {
                if case .text(let text, _, _) = item {
                    result += text
                }
            }
            return result
        }

        func waitUntil(
            timeout: Duration = .seconds(10),
            _ condition: @Sendable () async -> Bool
        ) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while ContinuousClock.now < deadline {
                if await condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("等待条件超时")
        }
    }

    private func startStack(dataDir: URL, agents: [AgentConfig]) async throws -> Stack {
        let store = ConfigStore(dataDirectory: dataDir)
        let config = try store.loadOrCreate()
        let registry = try JSONAgentRegistry(configStore: store)
        for agent in agents {
            try await registry.add(agent)
        }
        let limits = GatewayLimits(
            maxConcurrent: 16,
            maxDepth: 4,
            invocationTimeout: .seconds(120),
            permissionTimeout: .seconds(30)
        )
        let vault = TokenVault()
        await vault.addIngressToken(config.ingressToken)
        let events = EventBus(historyLimit: limits.eventHistoryLimit)
        let endpoint = GatewayEndpoint()
        let broker = PermissionBroker(timeout: limits.permissionTimeout)
        let factory = ACPAgentSessionFactory(limits: limits, loginPath: LoginShellPath.resolve())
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
        let mcpHost = MCPServerHost(invokeAgent: invokeAgent, registry: registry, coordinator: coordinator)
        let authenticator = IngressAuthenticator(tokenVault: vault)
        let gateway = GatewayHost(
            mcpHost: mcpHost,
            authenticator: authenticator,
            endpoint: endpoint,
            events: events
        )
        let port = try await gateway.start(port: 0)
        return Stack(
            config: config,
            registry: registry,
            vault: vault,
            events: events,
            coordinator: coordinator,
            mcpHost: mcpHost,
            gateway: gateway,
            port: port
        )
    }

    func testRealAgentCallThroughGatewayAndMcpClient() async throws {
        guard let agentPath = findRealAgentExecutable() else {
            throw XCTSkip("真实 Agent 集成测试已跳过：安装 claude-agent-acp 并设置 POLYGATE_RUN_REAL_AGENT_TESTS=1 后运行")
        }
        let dataDir = makeTempDataDir()
        let claude = AgentConfig(
            id: AgentConfig.newID(),
            name: "Claude Real",
            command: agentPath,
            arguments: [],
            environment: [:],
            enabled: true
        )
        let dummyB = makeTestAgent(name: "Dummy B")
        let dummyC = makeTestAgent(name: "Dummy C")
        let dummyD = makeTestAgent(name: "Dummy D")
        let dummyE = makeTestAgent(name: "Dummy E")
        let stack = try await startStack(
            dataDir: dataDir,
            agents: [claude, dummyB, dummyC, dummyD, dummyE]
        )
        addTeardownBlock { await stack.gateway.stop() }

        // ---- 外部 MCP 客户端（静态 ingressToken）----
        let (client, transport) = stack.client(token: stack.config.ingressToken)
        let initResult = try await client.connect(transport: transport)
        XCTAssertEqual(initResult.serverInfo.name, "PolyGate")
        XCTAssertEqual(initResult.serverInfo.version, "0.1.3")

        let (tools, _) = try await client.listTools()
        XCTAssertEqual(tools.map(\.name), ["polygate_list_agents", "polygate_call_agent"])

        let listResult = try await stack.callTool(client, "polygate_list_agents", [:])
        XCTAssertEqual(listResult.isError, false)
        let listed = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(stack.text(of: listResult.content).utf8)) as? [[String: Any]]
        )
        XCTAssertTrue(listed.contains { ($0["id"] as? String) == claude.id && ($0["name"] as? String) == "Claude Real" })

        // 真实 Agent 调用
        let callResult = try await stack.callTool(
            client,
            "polygate_call_agent",
            [
                "agent": .string(claude.id),
                "prompt": .string("Reply with exactly one word: pong. Do not use any tools.")
            ]
        )
        XCTAssertEqual(callResult.isError, false)
        XCTAssertEqual(callResult.content.count, 1)
        let reply = stack.text(of: callResult.content)
        XCTAssertTrue(reply.lowercased().contains("pong"), "真实 Agent 回复应包含 pong，实际：\(reply)")

        // 事件与终态快照
        let snapshots = await stack.coordinator.allSnapshots()
        let snapshot = try XCTUnwrap(snapshots.first { $0.targetAgentID == claude.id })
        XCTAssertEqual(snapshot.state, .completed)
        XCTAssertEqual(snapshot.path, [claude.id])
        XCTAssertEqual(snapshot.rootID, snapshot.id)
        XCTAssertNil(snapshot.parentID)
        XCTAssertEqual(snapshot.stopReason, "end_turn")
        XCTAssertTrue(snapshot.output.lowercased().contains("pong"))

        let events = await stack.events.snapshot().events
        let completedEvent = events.contains { event in
            if case .invocationUpdated(let snap) = event.payload {
                return snap.id == snapshot.id && snap.state == .completed
            }
            return false
        }
        XCTAssertTrue(completedEvent, "应发布 completed 事件")

        // 调用结束后短期 token 已撤销
        let tokenStillThere = await stack.vault.hasToken(forInvocationID: snapshot.id)
        XCTAssertFalse(tokenStillThere, "调用进入终态后短期 token 必须撤销")
        // 静态 ingress token 仍有效
        let ingressResolved = await stack.vault.resolveToken(stack.config.ingressToken)
        XCTAssertEqual(ingressResolved, CallerContext.external)

        // 非法参数 → -32602
        do {
            _ = try await stack.callTool(client, "polygate_call_agent", ["agent": .string(claude.id)])
            XCTFail("缺 prompt 应返回 -32602")
        } catch let error as MCPError {
            XCTAssertEqual(error.code, -32602)
        }

        // 业务错误 → isError 文本
        let missingResult = try await stack.callTool(client, "polygate_call_agent", [
            "agent": .string("00000000-0000-4000-8000-00000000ffff"),
            "prompt": .string("ping")
        ])
        XCTAssertEqual(missingResult.isError, true)
        XCTAssertTrue(stack.text(of: missingResult.content).hasPrefix("AGENT_NOT_FOUND: "))

        await client.disconnect()

        // ---- 短期 token：自身调用 / 循环 / 深度 在进入执行前被拒 ----
        let selfToken = await stack.vault.mintShortLived(invocationID: "inv-self", agentID: claude.id, path: [claude.id])
        let (selfClient, selfTransport) = stack.client(token: selfToken)
        _ = try await selfClient.connect(transport: selfTransport)
        let selfResult = try await stack.callTool(selfClient, "polygate_call_agent", [
            "agent": .string(claude.id),
            "prompt": .string("ping")
        ])
        XCTAssertEqual(selfResult.isError, true)
        XCTAssertTrue(stack.text(of: selfResult.content).hasPrefix("SELF_CALL_REJECTED: "), stack.text(of: selfResult.content))
        await selfClient.disconnect()

        let recursionToken = await stack.vault.mintShortLived(
            invocationID: "inv-rec",
            agentID: dummyB.id,
            path: [claude.id, dummyB.id]
        )
        let (recursionClient, recursionTransport) = stack.client(token: recursionToken)
        _ = try await recursionClient.connect(transport: recursionTransport)
        let recursionResult = try await stack.callTool(recursionClient, "polygate_call_agent", [
            "agent": .string(claude.id),
            "prompt": .string("ping")
        ])
        XCTAssertEqual(recursionResult.isError, true)
        XCTAssertTrue(stack.text(of: recursionResult.content).hasPrefix("RECURSION_REJECTED: "), stack.text(of: recursionResult.content))
        await recursionClient.disconnect()

        let depthToken = await stack.vault.mintShortLived(
            invocationID: "inv-depth",
            agentID: dummyD.id,
            path: [claude.id, dummyB.id, dummyC.id, dummyD.id]
        )
        let (depthClient, depthTransport) = stack.client(token: depthToken)
        _ = try await depthClient.connect(transport: depthTransport)
        let depthResult = try await stack.callTool(depthClient, "polygate_call_agent", [
            "agent": .string(dummyE.id),
            "prompt": .string("ping")
        ])
        XCTAssertEqual(depthResult.isError, true)
        XCTAssertTrue(stack.text(of: depthResult.content).hasPrefix("DEPTH_EXCEEDED: "), stack.text(of: depthResult.content))
        await depthClient.disconnect()

        // ---- 被撤销的短期 token：即使旧 MCP 会话仍在也 401 ----
        let rawToken = await stack.vault.mintShortLived(
            invocationID: "inv-raw",
            agentID: dummyB.id,
            path: [dummyB.id]
        )
        let initBody = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": Version.latest,
                "capabilities": [String: Any](),
                "clientInfo": ["name": "raw", "version": "0.1.0"]
            ]
        ])
        let handshake = try await stack.rawRequest(
            method: "POST",
            headers: ["Authorization": "Bearer \(rawToken)"],
            body: initBody
        )
        XCTAssertEqual(handshake.status, 200)
        let sessionID = try XCTUnwrap(handshake.headers.value(forHTTPHeaderField: "MCP-Session-Id"))

        await stack.vault.revoke(invocationID: "inv-raw")
        let toolsBody = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/list",
            "params": [String: Any]()
        ])
        let revoked = try await stack.rawRequest(
            method: "POST",
            headers: [
                "Authorization": "Bearer \(rawToken)",
                "MCP-Session-Id": sessionID,
                "MCP-Protocol-Version": Version.latest
            ],
            body: toolsBody
        )
        XCTAssertEqual(revoked.status, 401)
        let revokedJSON = try JSONSerialization.jsonObject(with: revoked.data) as? [String: Any]
        XCTAssertEqual(revokedJSON?["error"] as? String, "unauthorized")

        await stack.gateway.stop()
    }
}
