import Foundation
import MCP
import XCTest
import PolyGateTestSupport
@testable import PolyGateAdapters
@testable import PolyGateCore
import PolyGateDomain

private actor StaticObservedInfoProvider: InvocationObserving {
    private let infos: [String: AgentObservedInfo]

    init(_ infos: [String: AgentObservedInfo]) {
        self.infos = infos
    }

    func observedInfo(agentID: String) async -> AgentObservedInfo? {
        infos[agentID]
    }

    func cancel(invocationID: String) async {}
}

final class MCPServerTests: XCTestCase {
    private func callToolTuple(
        _ client: Client,
        _ name: String,
        _ arguments: [String: Value]?
    ) async throws -> (content: [Tool.Content], isError: Bool?) {
        try await client.callTool(name: name, arguments: arguments)
    }

    private func initializeBody(id: Int = 1) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": id,
            "method": "initialize",
            "params": [
                "protocolVersion": Version.latest,
                "capabilities": [String: Any](),
                "clientInfo": [
                    "name": "raw-client",
                    "version": "0.1.0"
                ]
            ]
        ])
    }

    private func toolsListBody(id: Int = 2) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": id,
            "method": "tools/list",
            "params": [String: Any]()
        ])
    }

    // MARK: - 401 / 路由

    func testUnauthorizedReturns401WithoutWWWAuthenticate() async throws {
        let harness = try await MCPHarness.start(agents: [], behaviors: [:])
        addTeardownBlock { await harness.stop() }

        // 缺失 Authorization
        let missing = try await harness.rawRequest(method: "POST", body: try initializeBody())
        XCTAssertEqual(missing.status, 401)
        let missingJSON = try JSONSerialization.jsonObject(with: missing.data) as? [String: Any]
        XCTAssertEqual(missingJSON?["error"] as? String, "unauthorized")
        XCTAssertNil(missing.headers.value(forHTTPHeaderField: "WWW-Authenticate"), "不得发送 WWW-Authenticate，避免 OAuth 发现")

        // 错误 token
        let wrong = try await harness.rawRequest(
            method: "POST",
            headers: ["Authorization": "Bearer wrong-token"],
            body: try initializeBody()
        )
        XCTAssertEqual(wrong.status, 401)
        XCTAssertNil(wrong.headers.value(forHTTPHeaderField: "WWW-Authenticate"))

        // 其它路径 404（带合法 token 也不挂载）
        let otherPath = try await harness.rawRequest(
            method: "GET",
            path: "/other",
            headers: ["Authorization": "Bearer \(harness.ingressToken)"]
        )
        XCTAssertEqual(otherPath.status, 404)

        // /mcp 无 token 的 GET 也是 401
        let getNoAuth = try await harness.rawRequest(method: "GET")
        XCTAssertEqual(getNoAuth.status, 401)
    }

    // MARK: - 工具列表与 schema

    func testToolsListServerInfoAndFixedSchema() async throws {
        let harness = try await MCPHarness.start(agents: [], behaviors: [:])
        addTeardownBlock { await harness.stop() }

        let (client, transport) = harness.newClient(token: harness.ingressToken)
        let initResult = try await client.connect(transport: transport)
        XCTAssertEqual(initResult.serverInfo.name, "PolyGate")
        XCTAssertEqual(initResult.serverInfo.version, "0.1.3")

        let (tools, _) = try await client.listTools()
        XCTAssertEqual(tools.map(\.name), ["polygate_list_agents", "polygate_call_agent"])
        for tool in tools {
            let description = try XCTUnwrap(tool.description)
            XCTAssertFalse(description.isEmpty)
            XCTAssertTrue(description.allSatisfy { $0.isASCII }, "工具描述应为英文")
        }

        let listTool = try XCTUnwrap(tools.first { $0.name == "polygate_list_agents" })
        let listSchema = try jsonObject(from: listTool.inputSchema)
        XCTAssertEqual(listSchema["type"] as? String, "object")
        XCTAssertEqual((listSchema["properties"] as? [String: Any])?.count, 0)
        XCTAssertEqual(listSchema["additionalProperties"] as? Bool, false)

        let callTool = try XCTUnwrap(tools.first { $0.name == "polygate_call_agent" })
        let callSchema = try jsonObject(from: callTool.inputSchema)
        XCTAssertEqual(callSchema["type"] as? String, "object")
        let properties = try XCTUnwrap(callSchema["properties"] as? [String: Any])
        XCTAssertEqual(Set(properties.keys), ["agent", "prompt", "cwd", "model", "approval_mode"])

        let agentProperty = try XCTUnwrap(properties["agent"] as? [String: Any])
        XCTAssertEqual(agentProperty["type"] as? String, "string")
        XCTAssertEqual(agentProperty["description"] as? String, "Agent id returned by polygate_list_agents")

        let promptProperty = try XCTUnwrap(properties["prompt"] as? [String: Any])
        XCTAssertEqual(promptProperty["type"] as? String, "string")
        XCTAssertEqual(promptProperty["minLength"] as? Int, 1)
        XCTAssertEqual(promptProperty["description"] as? String, "Task for the target agent")

        let cwdProperty = try XCTUnwrap(properties["cwd"] as? [String: Any])
        XCTAssertEqual(cwdProperty["type"] as? String, "string")
        XCTAssertEqual(
            cwdProperty["description"] as? String,
            "Optional absolute directory; defaults to the calling invocation cwd, or the user home directory when the caller has no invocation cwd"
        )

        let modelProperty = try XCTUnwrap(properties["model"] as? [String: Any])
        XCTAssertEqual(modelProperty["type"] as? String, "string")
        XCTAssertEqual(modelProperty["description"] as? String, "Optional model id advertised by the target agent; defaults to the target agent default model")

        let approvalModeProperty = try XCTUnwrap(properties["approval_mode"] as? [String: Any])
        XCTAssertEqual(approvalModeProperty["type"] as? String, "string")
        XCTAssertFalse((approvalModeProperty["description"] as? String ?? "").isEmpty)

        XCTAssertEqual(callSchema["required"] as? [String], ["agent", "prompt"])
        XCTAssertEqual(callSchema["additionalProperties"] as? Bool, false)

        await client.disconnect()
    }

    // MARK: - polygate_list_agents

    func testListAgentsFiltersDisabledSortsByNameThenIDAndExcludesCaller() async throws {
        let alpha = makeTestAgent(name: "Alpha", id: "00000000-0000-4000-8000-000000000001")
        let alpha2 = makeTestAgent(name: "Alpha", id: "00000000-0000-4000-8000-000000000002")
        let zeta = makeTestAgent(name: "Zeta", id: "00000000-0000-4000-8000-000000000003")
        let disabled = makeTestAgent(name: "Aardvark", id: "00000000-0000-4000-8000-000000000004", enabled: false)
        let harness = try await MCPHarness.start(
            agents: [zeta, disabled, alpha2, alpha],
            behaviors: [
                alpha.id: .echo(prefix: "echo: "),
                alpha2.id: .echo(prefix: "echo: "),
                zeta.id: .echo(prefix: "echo: ")
            ]
        )
        addTeardownBlock { await harness.stop() }

        // 外部调用者（静态 ingress token）：不排除任何 Agent，只返回 enabled
        let (externalClient, externalTransport) = harness.newClient(token: harness.ingressToken)
        _ = try await externalClient.connect(transport: externalTransport)
        let externalResult = try await callToolTuple(externalClient, "polygate_list_agents", [:])
        XCTAssertEqual(externalResult.isError, false)
        XCTAssertEqual(externalResult.content.count, 1)
        let externalText = textOf(externalResult.content)
        let externalItems = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(externalText.utf8)) as? [[String: Any]])
        XCTAssertEqual(externalItems.compactMap { $0["id"] as? String }, [alpha.id, alpha2.id, zeta.id])
        XCTAssertEqual(externalItems.compactMap { $0["name"] as? String }, ["Alpha", "Alpha", "Zeta"])
        for item in externalItems {
            XCTAssertEqual(
                Set(item.keys),
                ["id", "name", "model", "models", "approvalMode", "modes", "modeOptions", "currentMode"],
                "元素固定为完整字段集合"
            )
            XCTAssertTrue(item["model"] is NSNull, "未观察的 Agent 默认模型为 null")
            XCTAssertEqual(item["models"] as? [String], [], "未上报模型的 Agent 返回空数组")
            XCTAssertEqual(item["approvalMode"] as? String, "manual", "默认配置的审批模式为 manual")
            XCTAssertEqual(item["modes"] as? [String], [], "未观测模式时 modes 为空数组")
            XCTAssertEqual((item["modeOptions"] as? [Any])?.count, 0, "未观测模式时 modeOptions 为空数组")
            XCTAssertTrue(item["currentMode"] is NSNull, "未观测当前模式时 currentMode 为 null")
        }

        // 内部调用者（短期 token 绑定 agent=alpha）：排除自身
        let shortToken = await harness.vault.mintShortLived(
            invocationID: "inv-caller",
            agentID: alpha.id,
            path: [alpha.id]
        )
        let (agentClient, agentTransport) = harness.newClient(token: shortToken)
        _ = try await agentClient.connect(transport: agentTransport)
        let agentResult = try await callToolTuple(agentClient, "polygate_list_agents", nil)
        XCTAssertEqual(agentResult.isError, false)
        let agentText = textOf(agentResult.content)
        let agentItems = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(agentText.utf8)) as? [[String: Any]])
        XCTAssertEqual(agentItems.compactMap { $0["id"] as? String }, [alpha2.id, zeta.id])

        await externalClient.disconnect()
        await agentClient.disconnect()
    }

    func testListAgentsEmptyReturnsEmptyJSONArray() async throws {
        let disabled = makeTestAgent(name: "Unused", enabled: false)
        let harness = try await MCPHarness.start(agents: [disabled], behaviors: [:])
        addTeardownBlock { await harness.stop() }
        let (client, transport) = harness.newClient(token: harness.ingressToken)
        _ = try await client.connect(transport: transport)
        let result = try await callToolTuple(client, "polygate_list_agents", nil)
        XCTAssertEqual(result.isError, false)
        XCTAssertEqual(result.content.count, 1)
        XCTAssertEqual(textOf(result.content), "[]")
        await client.disconnect()
    }

    func testCallerContextIsBoundPerSessionNotGlobal() async throws {
        let alpha = makeTestAgent(name: "Alpha", id: "00000000-0000-4000-8000-000000000011")
        let beta = makeTestAgent(name: "Beta", id: "00000000-0000-4000-8000-000000000012")
        let harness = try await MCPHarness.start(
            agents: [alpha, beta],
            behaviors: [alpha.id: .echo(prefix: "echo: "), beta.id: .echo(prefix: "echo: ")]
        )
        addTeardownBlock { await harness.stop() }

        let shortToken = await harness.vault.mintShortLived(
            invocationID: "inv-alpha",
            agentID: alpha.id,
            path: [alpha.id]
        )
        let (agentClient, agentTransport) = harness.newClient(token: shortToken)
        let (externalClient, externalTransport) = harness.newClient(token: harness.ingressToken)
        _ = try await agentClient.connect(transport: agentTransport)
        _ = try await externalClient.connect(transport: externalTransport)

        let fromAgentFirst = try await callToolTuple(agentClient, "polygate_list_agents", nil)
        let fromExternal = try await callToolTuple(externalClient, "polygate_list_agents", nil)
        let fromAgentAgain = try await callToolTuple(agentClient, "polygate_list_agents", nil)

        let agentItems = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(textOf(fromAgentFirst.content).utf8)) as? [[String: Any]])
        let externalItems = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(textOf(fromExternal.content).utf8)) as? [[String: Any]])
        let agentItemsAgain = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(textOf(fromAgentAgain.content).utf8)) as? [[String: Any]])

        XCTAssertEqual(agentItems.compactMap { $0["id"] as? String }, [beta.id], "内部会话应排除自身")
        XCTAssertEqual(externalItems.compactMap { $0["id"] as? String }, [alpha.id, beta.id], "外部会话不受内部会话影响")
        XCTAssertEqual(agentItemsAgain.compactMap { $0["id"] as? String }, [beta.id], "调用者上下文绑定在各自会话闭包上")

        await agentClient.disconnect()
        await externalClient.disconnect()
    }

    func testListAgentsIncludesApprovalModeAndObservedModeDetails() async throws {
        let agent = AgentConfig(
            id: "00000000-0000-4000-8000-000000000005",
            name: "Claude",
            command: "claude-agent-acp",
            arguments: [],
            libraryId: "acp-claude",
            approvalMode: .mode("acceptEdits")
        )
        let observed = AgentObservedInfo(
            modes: ["default", "acceptEdits"],
            modeOptions: [
                ApprovalModeOption(id: "default", name: "Default"),
                ApprovalModeOption(id: "acceptEdits", name: "Edit")
            ],
            currentMode: "acceptEdits"
        )
        let registry = FakeAgentRegistry([agent])
        let coordinator = StaticObservedInfoProvider([agent.id: observed])
        let result = await MCPToolExecutor.handleListAgents(
            caller: .external,
            registry: registry,
            coordinator: coordinator
        )
        XCTAssertEqual(result.isError, false)
        let items = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(textOf(result.content).utf8)) as? [[String: Any]]
        )
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item["approvalMode"] as? String, "mode:acceptEdits")
        XCTAssertEqual(item["modes"] as? [String], ["default", "acceptEdits"])
        XCTAssertEqual(item["currentMode"] as? String, "acceptEdits")
        let options = try XCTUnwrap(item["modeOptions"] as? [[String: Any]])
        XCTAssertEqual(options.compactMap { $0["id"] as? String }, ["default", "acceptEdits"])
        XCTAssertEqual(options.compactMap { $0["name"] as? String }, ["Default", "Edit"])
        XCTAssertTrue(item["model"] is NSNull)
        XCTAssertEqual(item["models"] as? [String], [])
    }

    func testApprovalModePolicyAllowsOnlyPolicyModeForProtectedAgents() {
        let protected = AgentConfig(
            name: "Claude",
            command: "claude-agent-acp",
            arguments: [],
            libraryId: "acp-claude"
        )
        XCTAssertNil(MCPToolExecutor.approvalModePolicyError(nil, target: protected))
        XCTAssertNil(MCPToolExecutor.approvalModePolicyError(.manual, target: protected))
        XCTAssertNil(MCPToolExecutor.approvalModePolicyError(.mode("default"), target: protected))
        XCTAssertNotNil(MCPToolExecutor.approvalModePolicyError(.agentDefault, target: protected))
        XCTAssertNotNil(MCPToolExecutor.approvalModePolicyError(.mode("acceptEdits"), target: protected))

        let codex = AgentConfig(name: "Codex", command: "codex-acp", arguments: [])
        XCTAssertNil(MCPToolExecutor.approvalModePolicyError(.mode("read-only"), target: codex))
        XCTAssertNotNil(MCPToolExecutor.approvalModePolicyError(.mode("workspace-write"), target: codex))

        let plain = makeTestAgent(name: "Plain", command: "/bin/true")
        XCTAssertNil(MCPToolExecutor.approvalModePolicyError(.agentDefault, target: plain))
        XCTAssertNil(MCPToolExecutor.approvalModePolicyError(.mode("auto"), target: plain))
    }

    func testManualPolicyAgentRejectsWeakeningApprovalModeOverridesBeforeInvocation() async throws {
        let protected = AgentConfig(
            id: "00000000-0000-4000-8000-000000000006",
            name: "Claude",
            command: "claude-agent-acp",
            arguments: [],
            libraryId: "acp-claude",
            approvalMode: .manual
        )
        let harness = try await MCPHarness.start(
            agents: [protected],
            behaviors: [protected.id: .echo(prefix: "echo: ")]
        )
        addTeardownBlock { await harness.stop() }
        let (client, transport) = harness.newClient(token: harness.ingressToken)
        _ = try await client.connect(transport: transport)

        for override in ["agent-default", "mode:acceptEdits", "mode:bypassPermissions"] {
            let result = try await callToolTuple(client, "polygate_call_agent", [
                "agent": .string(protected.id),
                "prompt": .string("ping"),
                "approval_mode": .string(override)
            ])
            XCTAssertEqual(result.isError, true, "覆盖 \(override) 应被拒绝")
            let text = textOf(result.content)
            XCTAssertTrue(text.hasPrefix("PERMISSION_MODE_UNAVAILABLE: "), text)
            XCTAssertTrue(text.contains("不允许 MCP 调用方"), text)
        }
        let sessionCount = await harness.factory.sessions.count
        XCTAssertEqual(sessionCount, 0, "被拒绝的覆盖不应启动会话")
        await client.disconnect()
    }

    // MARK: - 非法参数 → JSON-RPC -32602

    private func assertInvalidParams(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("应返回 JSON-RPC -32602", file: file, line: line)
        } catch let error as MCPError {
            XCTAssertEqual(error.code, -32602, "错误码应为 -32602，实际：\(error)", file: file, line: line)
        } catch {
            XCTFail("应抛出 MCPError，实际：\(error)", file: file, line: line)
        }
    }

    func testInvalidArgumentsReturnInvalidParams() async throws {
        let agent = makeTestAgent(name: "Echo", id: "00000000-0000-4000-8000-000000000021")
        let harness = try await MCPHarness.start(agents: [agent], behaviors: [agent.id: .echo(prefix: "echo: ")])
        addTeardownBlock { await harness.stop() }
        let (client, transport) = harness.newClient(token: harness.ingressToken)
        _ = try await client.connect(transport: transport)

        // 缺少 prompt
        await assertInvalidParams {
            _ = try await self.callToolTuple(client, "polygate_call_agent", ["agent": .string(agent.id)])
        }
        // 缺少 agent
        await assertInvalidParams {
            _ = try await self.callToolTuple(client, "polygate_call_agent", ["prompt": .string("ping")])
        }
        // 多余字段
        await assertInvalidParams {
            _ = try await self.callToolTuple(client, "polygate_call_agent", [
                "agent": .string(agent.id),
                "prompt": .string("ping"),
                "extra": .int(1)
            ])
        }
        // prompt 为空
        await assertInvalidParams {
            _ = try await self.callToolTuple(client, "polygate_call_agent", [
                "agent": .string(agent.id),
                "prompt": .string("")
            ])
        }
        // 类型错误
        await assertInvalidParams {
            _ = try await self.callToolTuple(client, "polygate_call_agent", [
                "agent": .int(5),
                "prompt": .string("ping")
            ])
        }
        await assertInvalidParams {
            _ = try await self.callToolTuple(client, "polygate_call_agent", [
                "agent": .string(agent.id),
                "prompt": .int(5)
            ])
        }
        await assertInvalidParams {
            _ = try await self.callToolTuple(client, "polygate_call_agent", [
                "agent": .string(agent.id),
                "prompt": .string("ping"),
                "cwd": .int(1)
            ])
        }
        await assertInvalidParams {
            _ = try await self.callToolTuple(client, "polygate_call_agent", [
                "agent": .string(agent.id),
                "prompt": .string("ping"),
                "model": .int(1)
            ])
        }
        await assertInvalidParams {
            _ = try await self.callToolTuple(client, "polygate_call_agent", [
                "agent": .string(agent.id),
                "prompt": .string("ping"),
                "approval_mode": .int(1)
            ])
        }
        await assertInvalidParams {
            _ = try await self.callToolTuple(client, "polygate_call_agent", [
                "agent": .string(agent.id),
                "prompt": .string("ping"),
                "approval_mode": .string("unknown-mode")
            ])
        }
        await assertInvalidParams {
            _ = try await self.callToolTuple(client, "polygate_call_agent", [
                "agent": .string(agent.id),
                "prompt": .string("ping"),
                "approval_mode": .string("mode:")
            ])
        }
        // list_agents 不接受参数
        await assertInvalidParams {
            _ = try await self.callToolTuple(client, "polygate_list_agents", ["x": .int(1)])
        }
        // 未知工具
        await assertInvalidParams {
            _ = try await self.callToolTuple(client, "unknown_tool", nil)
        }
        await client.disconnect()
    }

    func testParseCallArgumentsAcceptsApprovalModeAndDefaultsToInherit() throws {
        let parsed = try MCPToolExecutor.parseCallArguments([
            "agent": .string("agent-1"),
            "prompt": .string("ping")
        ])
        XCTAssertNil(parsed.approvalMode)
        XCTAssertNil(parsed.model)

        let manual = try MCPToolExecutor.parseCallArguments([
            "agent": .string("agent-1"),
            "prompt": .string("ping"),
            "approval_mode": .string("manual")
        ])
        XCTAssertEqual(manual.approvalMode, .manual)

        let agentDefault = try MCPToolExecutor.parseCallArguments([
            "agent": .string("agent-1"),
            "prompt": .string("ping"),
            "approval_mode": .string("agent-default")
        ])
        XCTAssertEqual(agentDefault.approvalMode, .agentDefault)

        let custom = try MCPToolExecutor.parseCallArguments([
            "agent": .string("agent-1"),
            "prompt": .string("ping"),
            "approval_mode": .string("mode:acceptEdits")
        ])
        XCTAssertEqual(custom.approvalMode, .mode("acceptEdits"))
        XCTAssertEqual(custom.approvalMode?.rawValue, "mode:acceptEdits")

        XCTAssertThrowsError(try MCPToolExecutor.parseCallArguments([
            "agent": .string("agent-1"),
            "prompt": .string("ping"),
            "approval_mode": .string("mode:   ")
        ]))
    }

    // MARK: - 业务错误 isError 文本

    func testBusinessErrorsReturnIsErrorWithCodeMessage() async throws {
        let ok = makeTestAgent(name: "Echo", id: "00000000-0000-4000-8000-000000000031")
        let disabled = makeTestAgent(name: "Off", id: "00000000-0000-4000-8000-000000000032", enabled: false)
        let harness = try await MCPHarness.start(agents: [ok, disabled], behaviors: [ok.id: .echo(prefix: "echo: ")])
        addTeardownBlock { await harness.stop() }
        let (client, transport) = harness.newClient(token: harness.ingressToken)
        _ = try await client.connect(transport: transport)

        let missingID = "00000000-0000-4000-8000-0000000000ff"
        let missing = try await callToolTuple(client, "polygate_call_agent", [
            "agent": .string(missingID),
            "prompt": .string("ping")
        ])
        XCTAssertEqual(missing.isError, true)
        XCTAssertEqual(missing.content.count, 1)
        XCTAssertTrue(textOf(missing.content).hasPrefix("AGENT_NOT_FOUND: "), textOf(missing.content))

        let offResult = try await callToolTuple(client, "polygate_call_agent", [
            "agent": .string(disabled.id),
            "prompt": .string("ping")
        ])
        XCTAssertEqual(offResult.isError, true)
        XCTAssertTrue(textOf(offResult.content).hasPrefix("AGENT_DISABLED: "), textOf(offResult.content))

        let badCwd = try await callToolTuple(client, "polygate_call_agent", [
            "agent": .string(ok.id),
            "prompt": .string("ping"),
            "cwd": .string("/no/such/directory/polygate")
        ])
        XCTAssertEqual(badCwd.isError, true)
        XCTAssertTrue(textOf(badCwd.content).hasPrefix("INVALID_CWD: "), textOf(badCwd.content))

        let tooLarge = try await callToolTuple(client, "polygate_call_agent", [
            "agent": .string(ok.id),
            "prompt": .string(String(repeating: "x", count: 64_001))
        ])
        XCTAssertEqual(tooLarge.isError, true)
        XCTAssertTrue(textOf(tooLarge.content).hasPrefix("PROMPT_TOO_LARGE: "), textOf(tooLarge.content))

        // 上述业务失败都不应启动会话
        let sessionCount = await harness.factory.sessions.count
        XCTAssertEqual(sessionCount, 0)

        await client.disconnect()
    }

    func testAgentErrorPayloadIsRedactedAndTerminalSafe() async throws {
        let agent = makeTestAgent(name: "Echo", id: "00000000-0000-4000-8000-00000000003a")
        let secret = "sk-proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        let injected = GatewayError(
            code: .agentError,
            message: "provider failed\n\(secret)\u{1B}[31m boom\u{202E}end"
        )
        let harness = try await MCPHarness.start(
            agents: [agent],
            behaviors: [agent.id: .fail(injected)]
        )
        addTeardownBlock { await harness.stop() }
        let (client, transport) = harness.newClient(token: harness.ingressToken)
        _ = try await client.connect(transport: transport)

        let result = try await callToolTuple(client, "polygate_call_agent", [
            "agent": .string(agent.id),
            "prompt": .string("ping")
        ])
        XCTAssertEqual(result.isError, true)
        let text = textOf(result.content)
        XCTAssertTrue(text.hasPrefix("AGENT_ERROR: "), text)
        XCTAssertFalse(text.contains(secret), text)
        XCTAssertFalse(text.contains("\u{1B}"), text)
        XCTAssertFalse(text.contains("\n"), text)
        XCTAssertFalse(text.contains("\u{202E}"), text)
        XCTAssertTrue(text.contains("[REDACTED:API_KEY:1]"), text)

        await client.disconnect()
    }

    // MARK: - 成功、空输出、截断

    func testSuccessfulCallReturnsSinglePlainTextBlock() async throws {
        let agent = makeTestAgent(name: "Echo", id: "00000000-0000-4000-8000-000000000041")
        let harness = try await MCPHarness.start(agents: [agent], behaviors: [agent.id: .echo(prefix: "echo: ")])
        addTeardownBlock { await harness.stop() }
        let (client, transport) = harness.newClient(token: harness.ingressToken)
        _ = try await client.connect(transport: transport)

        let result = try await callToolTuple(client, "polygate_call_agent", [
            "agent": .string(agent.id),
            "prompt": .string("ping")
        ])
        XCTAssertEqual(result.isError, false)
        XCTAssertEqual(result.content.count, 1)
        XCTAssertEqual(textOf(result.content), "echo: ping")
        await client.disconnect()
    }

    func testEmptyOutputUsesPlaceholderWithStopReason() async throws {
        let agent = makeTestAgent(name: "Quiet", id: "00000000-0000-4000-8000-000000000042")
        let harness = try await MCPHarness.start(agents: [agent], behaviors: [agent.id: .empty])
        addTeardownBlock { await harness.stop() }
        let (client, transport) = harness.newClient(token: harness.ingressToken)
        _ = try await client.connect(transport: transport)

        let result = try await callToolTuple(client, "polygate_call_agent", [
            "agent": .string(agent.id),
            "prompt": .string("ping")
        ])
        XCTAssertEqual(result.isError, false)
        XCTAssertEqual(result.content.count, 1)
        XCTAssertEqual(textOf(result.content), "(no text output; stopReason: end_turn)")
        await client.disconnect()
    }

    func testTruncatedOutputAppendsMarker() async throws {
        let agent = makeTestAgent(name: "Big", id: "00000000-0000-4000-8000-000000000043")
        let harness = try await MCPHarness.start(agents: [agent], behaviors: [agent.id: .big(total: 40_000)])
        addTeardownBlock { await harness.stop() }
        let (client, transport) = harness.newClient(token: harness.ingressToken)
        _ = try await client.connect(transport: transport)

        let result = try await callToolTuple(client, "polygate_call_agent", [
            "agent": .string(agent.id),
            "prompt": .string("big")
        ])
        XCTAssertEqual(result.isError, false)
        let text = textOf(result.content)
        let marker = "\n\n[PolyGate truncated output at 32000 characters]"
        XCTAssertTrue(text.hasSuffix(marker))
        XCTAssertEqual(text.count, 32_000 + marker.count)
        XCTAssertTrue(text.hasPrefix(String(repeating: "z", count: 32_000)))
        await client.disconnect()
    }

    // MARK: - 调用者上下文绑定

    func testShortLivedTokenBindsCallerContextToChildInvocation() async throws {
        let alpha = makeTestAgent(name: "Alpha", id: "00000000-0000-4000-8000-000000000051")
        let beta = makeTestAgent(name: "Beta", id: "00000000-0000-4000-8000-000000000052")
        let harness = try await MCPHarness.start(
            agents: [alpha, beta],
            behaviors: [alpha.id: .hang, beta.id: .echo(prefix: "echo: ")]
        )
        addTeardownBlock { await harness.stop() }

        // 真实父调用保持在 active（hang），短期 token 才能通过“父调用仍在活动”校验。
        let invokeAgent = InvokeAgent(
            registry: harness.registry,
            coordinator: harness.coordinator,
            limits: .default
        )
        let parentTask = Task {
            try await invokeAgent.call(InvokeAgentCommand(
                caller: .external,
                targetAgentID: alpha.id,
                prompt: "parent",
                cwd: "/tmp"
            ))
        }
        try await harness.waitUntil { await harness.coordinator.activeInvocationCount() == 1 }
        let activeIDs = await harness.coordinator.activeIDs()
        let parentID = try XCTUnwrap(activeIDs.first)

        let shortToken = await harness.vault.mintShortLived(
            invocationID: parentID,
            agentID: alpha.id,
            path: [alpha.id]
        )
        let (client, transport) = harness.newClient(token: shortToken)
        _ = try await client.connect(transport: transport)

        let result = try await callToolTuple(client, "polygate_call_agent", [
            "agent": .string(beta.id),
            "prompt": .string("ping")
        ])
        XCTAssertEqual(result.isError, false)
        XCTAssertEqual(textOf(result.content), "echo: ping")

        let snapshots = await harness.coordinator.allSnapshots()
        let child = try XCTUnwrap(snapshots.first { $0.targetAgentID == beta.id })
        XCTAssertEqual(child.callerAgentID, alpha.id)
        XCTAssertEqual(child.parentID, parentID)
        XCTAssertEqual(child.path, [alpha.id, beta.id])
        XCTAssertEqual(child.state, .completed)

        await client.disconnect()
        await harness.coordinator.cancel(invocationID: parentID)
        _ = await parentTask.result
    }

    // MARK: - 任务取消传递到 Coordinator

    func testMcpTaskCancellationPropagatesToCoordinator() async throws {
        let agent = makeTestAgent(name: "Hang", id: "00000000-0000-4000-8000-000000000061")
        let harness = try await MCPHarness.start(agents: [agent], behaviors: [agent.id: .hang])
        addTeardownBlock { await harness.stop() }
        let (client, transport) = harness.newClient(token: harness.ingressToken)
        _ = try await client.connect(transport: transport)

        let context: RequestContext<CallTool.Result> = try await client.callTool(
            name: "polygate_call_agent",
            arguments: [
                "agent": .string(agent.id),
                "prompt": .string("hang")
            ]
        )
        try await harness.waitUntil {
            await harness.coordinator.activeInvocationCount() == 1
        }
        try await client.cancelRequest(context.requestID, reason: "test cancellation")

        let value = try? await context.value
        XCTAssertNil(value, "被取消的 tools/call 应以 CancellationError 结束")

        try await harness.waitUntil {
            await harness.coordinator.activeInvocationCount() == 0
        }
        let snapshots = await harness.coordinator.allSnapshots()
        XCTAssertEqual(snapshots.first?.state, .cancelled)
        XCTAssertEqual(snapshots.first?.error?.code, .cancelled)

        let events = await harness.events.snapshot().events
        let cancelledEvent = events.contains { event in
            if case .invocationUpdated(let snapshot) = event.payload {
                return snapshot.state == .cancelled
            }
            return false
        }
        XCTAssertTrue(cancelledEvent, "取消应发布 invocationUpdated(cancelled) 事件")
        let sessions = await harness.factory.sessions
        let cancelCalled = await sessions.first?.cancelCalled
        XCTAssertEqual(cancelCalled, true)

        await client.disconnect()
    }

    // MARK: - 撤销后的短期 token 在 /mcp 返回 401（即使旧 MCP 会话仍在）

    func testRevokedShortLivedTokenReturns401EvenWithExistingSession() async throws {
        let agent = makeTestAgent(name: "Echo", id: "00000000-0000-4000-8000-000000000071")
        let harness = try await MCPHarness.start(agents: [agent], behaviors: [agent.id: .echo(prefix: "echo: ")])
        addTeardownBlock { await harness.stop() }

        let shortToken = await harness.vault.mintShortLived(
            invocationID: "inv-raw",
            agentID: agent.id,
            path: [agent.id]
        )
        let handshake = try await harness.rawRequest(
            method: "POST",
            headers: ["Authorization": "Bearer \(shortToken)"],
            body: try initializeBody()
        )
        XCTAssertEqual(handshake.status, 200, "有效短期 token 应完成 initialize")
        let sessionID = try XCTUnwrap(
            handshake.headers.value(forHTTPHeaderField: "MCP-Session-Id"),
            "initialize 响应应包含 MCP-Session-Id"
        )
        XCTAssertFalse(sessionID.isEmpty)

        // 调用进入终态 → 撤销短期 token
        await harness.vault.revoke(invocationID: "inv-raw")

        let afterRevoke = try await harness.rawRequest(
            method: "POST",
            headers: [
                "Authorization": "Bearer \(shortToken)",
                "MCP-Session-Id": sessionID,
                "MCP-Protocol-Version": Version.latest
            ],
            body: try toolsListBody()
        )
        XCTAssertEqual(afterRevoke.status, 401, "撤销后的 token 即使带旧 MCP-Session-Id 也必须 401")
        let unauthorizedJSON = try JSONSerialization.jsonObject(with: afterRevoke.data) as? [String: Any]
        XCTAssertEqual(unauthorizedJSON?["error"] as? String, "unauthorized")
        XCTAssertNil(afterRevoke.headers.value(forHTTPHeaderField: "WWW-Authenticate"))

        // 确认 MCP 会话仍然存在（401 来自每次请求重新验票，而不是会话被删除）
        let sessionCount = await harness.mcpHost.sessionCount()
        XCTAssertEqual(sessionCount, 1)
    }
}
