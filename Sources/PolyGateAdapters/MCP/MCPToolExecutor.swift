import Foundation
import MCP
import PolyGateCore
import PolyGateDomain

/// 一次性回调把调用 ID 交给取消处理器。
actor InvocationIDBox {
    /// 首次注册结果：是否首次注册，以及取消请求是否早于注册到达。
    struct Registration: Sendable {
        let isFirst: Bool
        let shouldCancel: Bool
    }

    private var id: String?
    private var cancelPending = false
    private var finished = false

    /// 注册调用 ID；仅首次注册返回 `isFirst`，取消先到时返回 `shouldCancel` 供调用方撤销。重复回调不再发布帧或误撤销。
    func set(_ id: String) -> Registration {
        guard self.id == nil, !finished else {
            return Registration(isFirst: false, shouldCancel: false)
        }
        self.id = id
        let shouldCancel = cancelPending
        cancelPending = false
        return Registration(isFirst: true, shouldCancel: shouldCancel)
    }

    /// 原子处理取消信号：已注册且未结束时返回 ID；尚未注册时设置待撤销标记；调用已结束时返回 nil。
    func registerCancel() -> String? {
        guard !finished else { return nil }
        if let id { return id }
        cancelPending = true
        return nil
    }

    /// 标记调用已结束，阻止完成后的迟到取消；保留 ID 供结果帧关联。
    func invalidate() {
        finished = true
        cancelPending = false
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
    /// 可选审批模式覆盖；nil 表示沿用目标 Agent 配置。
    let approvalMode: ApprovalMode?
}

/// MCP 工具调用执行：参数校验、Agent 列表与调用分发、协议帧上报。
enum MCPToolExecutor {
    /// 校验并解析 `polygate_call_agent` 的 arguments：仅允许 agent/prompt/cwd/model/approval_mode，prompt 非空。
    /// - Parameter arguments: MCP 工具调用传入的参数字典。
    /// - Returns: 规范化后的调用参数。
    /// - Throws: 参数缺失、类型错误、包含未知键或 prompt 为空时抛 `MCPError.invalidParams`。
    static func parseCallArguments(_ arguments: [String: Value]?) throws -> CallArguments {
        guard let arguments else {
            throw MCPError.invalidParams("Missing arguments: 'agent' and 'prompt' are required")
        }
        let allowed: Set<String> = ["agent", "prompt", "cwd", "model", "approval_mode"]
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
        var approvalMode: ApprovalMode?
        if let approvalModeValue = arguments["approval_mode"] {
            guard case .string(let approvalModeString) = approvalModeValue else {
                throw MCPError.invalidParams("Argument 'approval_mode' must be a string")
            }
            guard let parsedApprovalMode = ApprovalMode(rawValue: approvalModeString) else {
                throw MCPError.invalidParams("Invalid argument 'approval_mode': '\(approvalModeString)'")
            }
            approvalMode = parsedApprovalMode
        }
        return CallArguments(agent: agent, prompt: prompt, cwd: cwd, model: model, approvalMode: approvalMode)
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
        // 并发查询各 Agent 的观测信息，再按原排序组装结果，避免 N 次串行往返。
        let observedList = await withTaskGroup(of: (Int, AgentObservedInfo?).self) { group in
            for (index, agent) in filtered.enumerated() {
                group.addTask {
                    (index, await coordinator.observedInfo(agentID: agent.id))
                }
            }
            var results = [AgentObservedInfo?](repeating: nil, count: filtered.count)
            for await (index, observed) in group {
                results[index] = observed
            }
            return results
        }
        var items: [AgentSummary] = []
        items.reserveCapacity(filtered.count)
        for (index, agent) in filtered.enumerated() {
            let observed = observedList[index]
            items.append(AgentSummary(
                id: agent.id,
                name: agent.name,
                model: observed?.currentModel,
                models: observed?.models ?? [],
                approvalMode: agent.approvalMode.rawValue,
                modes: observed?.modes ?? [],
                modeOptions: observed?.modeOptions ?? [],
                currentMode: observed?.currentMode
            ))
        }
        let encoder = JSONEncoder()
        let data: Data
        do {
            data = try encoder.encode(items)
        } catch {
            return CallTool.Result(
                content: [textContent(GatewayErrorCode.agentError.mcpText(message: error.localizedDescription))],
                isError: true
            )
        }
        let text = String(decoding: data, as: UTF8.self)
        return CallTool.Result(content: [textContent(text)], isError: false)
    }

    /// 校验 MCP 调用方的审批模式覆盖是否允许作用于目标 Agent。
    ///
    /// 命中手动审批策略表的 Agent 只接受 `manual` 或与策略声明相同的 `mode:<id>`，
    /// 防止外部或受限调用方用 `agent-default` / 其他已上报模式弱化手动审批保证。
    static func approvalModePolicyError(
        _ override: ApprovalMode?,
        target: AgentConfig
    ) -> GatewayError? {
        guard let override else { return nil }
        guard let policy = PermissionModePolicy.policy(for: target), policy.requiresManualApprovalMode else {
            return nil
        }
        switch override {
        case .manual:
            return nil
        case .mode(let modeID):
            if let policyModeID = policy.modeID, modeID == policyModeID {
                return nil
            }
        case .agentDefault:
            break
        }
        return GatewayError(
            code: .permissionModeUnavailable,
            message: "受手动审批策略约束的 Agent「\(target.name)」不允许 MCP 调用方将审批模式覆盖为 \(override.rawValue)；请省略 approval_mode 沿用 Agent 配置，或使用 manual"
        )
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
            if let target = await registry.find(id: parsed.agent),
               target.enabled,
               let policyError = approvalModePolicyError(parsed.approvalMode, target: target) {
                return CallTool.Result(content: [textContent(policyError.mcpMessage)], isError: true)
            }
            let command = InvokeAgentCommand(
                caller: caller,
                targetAgentID: parsed.agent,
                prompt: parsed.prompt,
                cwd: parsed.cwd,
                model: parsed.model,
                approvalMode: parsed.approvalMode
            )
            let box = InvocationIDBox()
            var callArguments: [String: Any] = [
                "agent": parsed.agent,
                "prompt": parsed.prompt
            ]
            if let cwd = parsed.cwd { callArguments["cwd"] = cwd }
            if let model = parsed.model { callArguments["model"] = model }
            if let approvalMode = parsed.approvalMode { callArguments["approval_mode"] = approvalMode.rawValue }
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
                    let registration = await box.set(id)
                    if registration.shouldCancel {
                        await coordinator.cancel(invocationID: id)
                    }
                    if registration.isFirst, let events {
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
            if Task.isCancelled {
                // 等待取消真正送达协调器后再返回，避免 onCancel 中未跟踪 Task 尚未执行时调用已返回。
                if let id = await box.registerCancel() {
                    await coordinator.cancel(invocationID: id)
                }
            }
            await box.invalidate()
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
            if let events {
                let invocationID = await box.get()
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

/// `polygate_list_agents` 返回的数组元素：`{id, name, model, models, approvalMode, modes, modeOptions, currentMode}`。
struct AgentSummary: Codable, Sendable, Equatable {
    /// Agent 的唯一 id。
    let id: String
    /// Agent 的显示名称。
    let name: String
    /// Agent 当前对外声明的默认模型 id；未知时为 nil。
    let model: String?
    /// `polygate_call_agent.model` 可接受的模型 id 列表；未知时为空数组。
    let models: [String]
    /// 目标 Agent 配置的默认审批模式（`manual`、`agent-default` 或 `mode:<id>`）。
    let approvalMode: String
    /// 目标会话观测到的可选审批模式 id 列表；未知时为空数组。
    let modes: [String]
    /// 目标会话观测到的可选审批模式选项（含展示名）；未知时为空数组。
    let modeOptions: [ApprovalModeOption]
    /// 目标会话最近观测到的当前审批模式 id；未知时为 nil。
    let currentMode: String?

    /// `AgentSummary` 的 JSON 编码字段名。
    enum CodingKeys: String, CodingKey {
        case id, name, model, models, approvalMode, modes, modeOptions, currentMode
    }

    /// 编码为完整字段集合；`model` 与 `currentMode` 为 nil 时显式输出 JSON `null`。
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
        try container.encode(approvalMode, forKey: .approvalMode)
        try container.encode(modes, forKey: .modes)
        try container.encode(modeOptions, forKey: .modeOptions)
        if let currentMode {
            try container.encode(currentMode, forKey: .currentMode)
        } else {
            try container.encodeNil(forKey: .currentMode)
        }
    }
}
