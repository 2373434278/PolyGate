import Foundation
import MCP
import PolyGateCore
import PolyGateDomain

/// 一次性回调把调用 ID 交给取消处理器。
actor InvocationIDBox {
    private var id: String?
    private var cancelPending = false

    /// 注册调用 ID；若取消请求早于注册到达则返回 true，调用方需立即撤销该调用。重复回调不会覆盖已注册 ID。
    func set(_ id: String) -> Bool {
        guard self.id == nil else { return cancelPending }
        self.id = id
        return cancelPending
    }

    /// 原子处理取消信号：已注册 ID 时返回它（调用方需立即撤销）；尚未注册时设置待撤销标记并返回 nil。
    func registerCancel() -> String? {
        if let id { return id }
        cancelPending = true
        return nil
    }

    /// 返回已注册的调用 ID；尚未注册时返回 nil。
    func get() -> String? {
        id
    }
}

/// `polygate_call_agent` 解析后的调用参数。
struct CallArguments {
    /// 目标 Agent id。
    let agent: String
    /// 发送给目标 Agent 的 prompt（非空）。
    let prompt: String
    /// 可选工作目录；nil 表示沿用调用方 cwd。
    let cwd: String?
    /// 可选模型 id；空白字符串已规范化为 nil。
    let model: String?
}

/// MCP 工具调用执行：参数校验、Agent 列表与调用分发、协议帧上报。
enum MCPToolExecutor {
    /// 校验并解析 `polygate_call_agent` 的 arguments：仅允许 agent/prompt/cwd/model，prompt 非空。
    /// - Parameter arguments: MCP 工具调用传入的参数字典。
    /// - Returns: 规范化后的调用参数。
    /// - Throws: 参数缺失、类型错误、包含未知键或 prompt 为空时抛 `MCPError.invalidParams`。
    static func parseCallArguments(_ arguments: [String: Value]?) throws -> CallArguments {
        guard let arguments else {
            throw MCPError.invalidParams("Missing arguments: 'agent' and 'prompt' are required")
        }
        let allowed: Set<String> = ["agent", "prompt", "cwd", "model"]
        for key in arguments.keys where !allowed.contains(key) {
            throw MCPError.invalidParams("Unknown argument: '\(key)'")
        }
        guard let agentValue = arguments["agent"] else {
            throw MCPError.invalidParams("Missing required argument: 'agent'")
        }
        guard case .string(let agent) = agentValue else {
            throw MCPError.invalidParams("Argument 'agent' must be a string")
        }
        guard let promptValue = arguments["prompt"] else {
            throw MCPError.invalidParams("Missing required argument: 'prompt'")
        }
        guard case .string(let prompt) = promptValue else {
            throw MCPError.invalidParams("Argument 'prompt' must be a string")
        }
        guard !prompt.isEmpty else {
            throw MCPError.invalidParams("Argument 'prompt' must not be empty")
        }
        var cwd: String?
        if let cwdValue = arguments["cwd"] {
            guard case .string(let cwdString) = cwdValue else {
                throw MCPError.invalidParams("Argument 'cwd' must be a string")
            }
            cwd = cwdString
        }
        var model: String?
        if let modelValue = arguments["model"] {
            guard case .string(let modelString) = modelValue else {
                throw MCPError.invalidParams("Argument 'model' must be a string")
            }
            let trimmed = modelString.trimmingCharacters(in: .whitespacesAndNewlines)
            model = trimmed.isEmpty ? nil : trimmed
        }
        return CallArguments(agent: agent, prompt: prompt, cwd: cwd, model: model)
    }

    /// 执行 `polygate_list_agents`：过滤已启用且非调用方自身的 Agent，按 name、id 排序，
    /// 并附加协调器观测到的默认模型与可用模型列表，序列化为 JSON 文本返回。
    static func handleListAgents(
        caller: CallerContext,
        registry: any AgentRegistry,
        coordinator: any InvocationObserving
    ) async -> CallTool.Result {
        let agents = await registry.all()
        let filtered = agents
            .filter { $0.enabled && $0.id != caller.callingAgentID }
            .sorted { lhs, rhs in
                if lhs.name != rhs.name { return lhs.name < rhs.name }
                return lhs.id < rhs.id
            }
        var items: [AgentSummary] = []
        items.reserveCapacity(filtered.count)
        for agent in filtered {
            let observed = await coordinator.observedInfo(agentID: agent.id)
            items.append(AgentSummary(
                id: agent.id,
                name: agent.name,
                model: observed?.currentModel,
                models: observed?.models ?? []
            ))
        }
        let encoder = JSONEncoder()
        let data = (try? encoder.encode(items)) ?? Data("[]".utf8)
        let text = String(decoding: data, as: UTF8.self)
        return CallTool.Result(content: [textContent(text)], isError: false)
    }

    /// 分发并执行 MCP 工具调用；失败时把错误映射为 `isError: true` 的文本结果，而非抛出协议错误。
    static func callTool(
        params: CallTool.Parameters,
        caller: CallerContext,
        registry: any AgentRegistry,
        invokeAgent: any AgentInvoking,
        coordinator: any InvocationObserving,
        events: (any EventPublishing)? = nil
    ) async throws -> CallTool.Result {
        switch params.name {
        case "polygate_list_agents":
            if let arguments = params.arguments, !arguments.isEmpty {
                throw MCPError.invalidParams("polygate_list_agents takes no arguments")
            }
            return await handleListAgents(caller: caller, registry: registry, coordinator: coordinator)

        case "polygate_call_agent":
            let parsed = try parseCallArguments(params.arguments)
            let command = InvokeAgentCommand(
                caller: caller,
                targetAgentID: parsed.agent,
                prompt: parsed.prompt,
                cwd: parsed.cwd,
                model: parsed.model
            )
            let box = InvocationIDBox()
            var callArguments: [String: Any] = [
                "agent": parsed.agent,
                "prompt": parsed.prompt
            ]
            if let cwd = parsed.cwd { callArguments["cwd"] = cwd }
            if let model = parsed.model { callArguments["model"] = model }
            let requestPayload = ProtocolFramePayload.capped(jsonRPCString([
                "jsonrpc": "2.0",
                "id": "mcp-call",
                "method": "tools/call",
                "params": [
                    "name": "polygate_call_agent",
                    "arguments": callArguments
                ]
            ]))
            let callTask = Task {
                try Task.checkCancellation()
                return try await invokeAgent.call(command) { id in
                    let alreadyCancelled = await box.set(id)
                    if alreadyCancelled {
                        await coordinator.cancel(invocationID: id)
                    }
                    if let events {
                        await events.publish(.protocolFrame(ProtocolFrame(
                            invocationID: id,
                            channel: .mcp,
                            direction: .receive,
                            payload: requestPayload,
                            summary: "tools/call polygate_call_agent"
                        )))
                    }
                }
            }
            let outcome: Result<AgentCallResult, Error> = await withTaskCancellationHandler(operation: {
                await callTask.result
            }, onCancel: {
                callTask.cancel()
                Task {
                    if let id = await box.registerCancel() {
                        await coordinator.cancel(invocationID: id)
                    }
                    // 尚未注册时 registerCancel 已置待撤销标记，onStarted 中 set 返回 true 后补发撤销。
                }
            })
            let response: (text: String, isError: Bool)
            switch outcome {
            case .success(let result):
                let text = result.text.isEmpty
                    ? "(no text output; stopReason: \(result.stopReason))"
                    : result.text
                response = (text, false)
            case .failure(let error):
                if let gateway = error as? GatewayError {
                    response = (gateway.mcpMessage, true)
                } else if error is CancellationError {
                    response = (GatewayErrorCode.cancelled.mcpText(message: "调用已取消"), true)
                } else {
                    response = (GatewayErrorCode.agentError.mcpText(message: error.localizedDescription), true)
                }
            }
            if let events, let invocationID = await box.get() {
                let responsePayload = ProtocolFramePayload.capped(jsonRPCString([
                    "jsonrpc": "2.0",
                    "id": "mcp-call",
                    "result": [
                        "content": [["type": "text", "text": response.text]],
                        "isError": response.isError
                    ]
                ]))
                await events.publish(.protocolFrame(ProtocolFrame(
                    invocationID: invocationID,
                    channel: .mcp,
                    direction: .send,
                    payload: responsePayload,
                    summary: response.isError ? "tools/result (isError)" : "tools/result"
                )))
            }
            return CallTool.Result(content: [textContent(response.text)], isError: response.isError)

        default:
            throw MCPError.invalidParams("Unknown tool: '\(params.name)'")
        }
    }

    /// 构造不带注解与 `_meta` 的纯文本 MCP 内容块。
    static func textContent(_ text: String) -> Tool.Content {
        .text(text: text, annotations: nil, _meta: nil)
    }

    /// 将字典序列化为按键排序的紧凑 JSON 字符串；不可序列化时返回 `{}`。
    static func jsonRPCString(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// `polygate_list_agents` 返回的数组元素：`{id, name, model, models}`。
struct AgentSummary: Codable, Sendable, Equatable {
    /// Agent 的唯一 id。
    let id: String
    /// Agent 的显示名称。
    let name: String
    /// Agent 当前对外声明的默认模型 id；未知时为 nil。
    let model: String?
    /// `polygate_call_agent.model` 可接受的模型 id 列表；未知时为空数组。
    let models: [String]

    /// `AgentSummary` 的 JSON 编码字段名。
    enum CodingKeys: String, CodingKey {
        case id, name, model, models
    }

    /// 编码为 `{id, name, model, models}`；`model` 为 nil 时显式输出 JSON `null`。
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        if let model {
            try container.encode(model, forKey: .model)
        } else {
            try container.encodeNil(forKey: .model)
        }
        try container.encode(models, forKey: .models)
    }
}
