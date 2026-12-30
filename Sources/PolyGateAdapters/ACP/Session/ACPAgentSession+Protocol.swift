import Foundation
import PolyGateCore
import PolyGateDomain

extension ACPAgentSession {
    // MARK: - AgentSession 协议

    /// 注册协议帧回调。设置后帧会按产生顺序串行转发给 handler，而不再写入 `events` 流；
    /// 必须尽早调用，避免首个帧落入事件流。
    public func setProtocolFrameHandler(_ handler: @escaping @Sendable (ProtocolFrame) async -> Void) async {
        protocolFrameHandler = handler
    }

    /// 执行 ACP v1 `initialize` 握手，声明 PolyGate 客户端信息并协商协议版本。
    /// - Returns: 协议版本为 1 且包含是否支持 HTTP MCP 的 `AgentCapabilities`。
    /// - Throws: 响应非对象、缺少 `protocolVersion` 或版本不为 1 时抛出 `.protocolError`；
    ///   同时会把观察到的 Agent 信息合并进 `observedInfo` 并发出 `.observed` 事件。
    public func initialize() async throws -> AgentCapabilities {
        let params: [String: Any] = [
            "protocolVersion": 1,
            "clientCapabilities": [String: Any](),
            "clientInfo": [
                "name": "PolyGate",
                "version": "0.1.0"
            ]
        ]
        let result = try await requestResult(method: "initialize", params: params)
        guard let dict = result as? [String: Any] else {
            throw protocolFailureNow("initialize 响应不是 JSON 对象")
        }
        guard let versionNumber = dict["protocolVersion"] as? NSNumber else {
            throw protocolFailureNow("initialize 响应缺少 protocolVersion")
        }
        let version = versionNumber.intValue
        guard version == 1 else {
            throw protocolFailureNow("不支持的 ACP 协议版本：\(version)（仅支持 1）")
        }
        let agentCapabilities = dict["agentCapabilities"] as? [String: Any]
        let mcpCapabilities = agentCapabilities?["mcpCapabilities"] as? [String: Any]
        let promptCapabilities = agentCapabilities?["promptCapabilities"] as? [String: Any]
        let supportsHTTP = (mcpCapabilities?["http"] as? NSNumber)?.boolValue ?? false
        let agentInfo = dict["agentInfo"] as? [String: Any]
        let observed = AgentObservedInfo(
            supportsHTTPMCP: supportsHTTP,
            promptImage: (promptCapabilities?["image"] as? NSNumber)?.boolValue,
            embeddedContext: (promptCapabilities?["embeddedContext"] as? NSNumber)?.boolValue,
            loadSession: (agentCapabilities?["loadSession"] as? NSNumber)?.boolValue,
            protocolVersion: version,
            agentName: agentInfo?["name"] as? String,
            agentVersion: agentInfo?["version"] as? String
        )
        let merged = (observedInfo ?? AgentObservedInfo()).merging(observed)
        observedInfo = merged
        continuation.yield(.update(.observed(merged)))
        return AgentCapabilities(protocolVersion: version, supportsHTTPMCP: supportsHTTP)
    }

    /// 调用 `session/new` 创建 ACP 会话。
    /// - Parameters:
    ///   - cwd: 会话工作目录。
    ///   - mcpServers: 注入给 Agent 的 MCP 服务器列表；请求中的 `headers` 按键排序并编码为 ACP v1 的
    ///     `{name, value}` 数组。
    /// - Returns: 非空的 ACP `sessionId`。
    /// - Throws: 响应缺少或为空 `sessionId` 时抛出 `.protocolError`；成功后解析 modes/模型配置并发布 `.observed`。
    public func newSession(cwd: String, mcpServers: [MCPServerConfig]) async throws -> String {
        // ACP v1 McpServerHttp.headers 是 [{name, value}] 数组（非对象）。
        let serverValues: [[String: Any]] = mcpServers.map { server in
            let headers: [[String: String]] = server.headers
                .sorted { $0.key < $1.key }
                .map { ["name": $0.key, "value": $0.value] }
            return [
                "type": server.type,
                "name": server.name,
                "url": server.url,
                "headers": headers
            ]
        }
        let result = try await requestResult(
            method: "session/new",
            params: [
                "cwd": cwd,
                "mcpServers": serverValues
            ]
        )
        guard let dict = result as? [String: Any],
              let sessionID = dict["sessionId"] as? String,
              !sessionID.isEmpty else {
            throw protocolFailureNow("session/new 响应缺少 sessionId")
        }
        currentSessionID = sessionID
        let modesDict = dict["modes"] as? [String: Any]
        let modeObserved: AgentObservedInfo?
        if ACPModeConfigurationParser.allowsModeConfigurationParsing(policy: permissionModePolicy),
           let configuration = ACPModeConfigurationParser.parseModeConfiguration(
               from: dict["configOptions"] as? [[String: Any]] ?? [],
               policy: permissionModePolicy
           ) {
            modeObserved = applyModeConfiguration(configuration)
        } else if ACPModeConfigurationParser.allowsModeConfigurationParsing(policy: permissionModePolicy),
                  let legacy = ACPModeConfigurationParser.parseLegacyModeConfiguration(from: modesDict) {
            modeObserved = applyModeConfiguration(legacy)
        } else {
            modeObserved = nil
        }
        let modelInfo = ACPModeConfigurationParser.parseModelConfig(dict)
        if let modelInfo { modelConfigID = modelInfo.configID }
        var observed = AgentObservedInfo(
            currentModel: modelInfo?.info.currentModel,
            models: modelInfo?.info.models,
            modelOptions: modelInfo?.info.modelOptions
        )
        if let modeObserved {
            observed = observed.merging(modeObserved)
        }
        let merged = (observedInfo ?? AgentObservedInfo()).merging(observed)
        observedInfo = merged
        continuation.yield(.update(.observed(merged)))
        return sessionID
    }

    /// ACP `session/set_config_option`：切换当前会话模型（仅本次会话生效）。
    public func setSessionModel(sessionID: String, modelID: String) async throws {
        let result = try await requestResult(
            method: "session/set_config_option",
            params: [
                "sessionId": sessionID,
                "configId": modelConfigID,
                "value": modelID
            ],
            rpcErrorCode: .modelUnavailable
        )
        let expectedModelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dict = result as? [String: Any],
              let modelInfo = ACPModeConfigurationParser.parseModelConfig(dict) else {
            throw GatewayError(
                code: .modelUnavailable,
                message: "切换模型失败：Agent 响应未返回模型配置（期望 \(expectedModelID)）"
            )
        }
        let reported = modelInfo.info.currentModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !reported.isEmpty, reported == expectedModelID else {
            let shown = reported.isEmpty ? "空" : reported
            throw GatewayError(
                code: .modelUnavailable,
                message: "切换模型失败：Agent 返回当前模型 \(shown)（期望 \(expectedModelID)）"
            )
        }
        modelConfigID = modelInfo.configID
        let merged = (observedInfo ?? AgentObservedInfo()).merging(modelInfo.info)
        observedInfo = merged
        continuation.yield(.update(.observed(merged)))
    }

    /// 写回模式配置并生成观测信息；传入配置缺少当前模式时沿用已知值，避免被清空。
    func applyModeConfiguration(_ configuration: ACPModeConfiguration) -> AgentObservedInfo {
        var effective = configuration
        if effective.currentModeID == nil {
            effective.currentModeID = modeConfiguration?.currentModeID
        }
        modeConfiguration = effective
        return AgentObservedInfo(
            modes: effective.options.isEmpty ? nil : effective.options.map(\.id),
            currentMode: effective.currentModeID
        )
    }

    /// 按策略表将当前 Agent 切换到需要客户端逐次审批的手动权限模式，并返回选中的模式 id。
    public func enableClientApprovalMode(sessionID: String) async throws -> String {
        guard let policy = permissionModePolicy, policy.requiresManualApprovalMode, let expectedModeID = policy.modeID else {
            throw GatewayError(
                code: .permissionModeUnavailable,
                message: "目标 Agent 不支持手动权限审批模式"
            )
        }
        if let versionError = ACPModeConfigurationParser.approvalModeVersionError(policy: policy, observedInfo: observedInfo) {
            throw versionError
        }
        guard let configuration = modeConfiguration,
              let selected = ACPModeConfigurationParser.approvalModeOption(in: configuration.options, expectedModeID: expectedModeID) else {
            throw GatewayError(
                code: .permissionModeUnavailable,
                message: "目标 Agent 未提供手动权限审批模式 \(expectedModeID)"
            )
        }
        let method: String
        let result: Any
        if let configID = configuration.configID, !configID.isEmpty {
            method = "session/set_config_option"
            result = try await requestResult(
                method: method,
                params: [
                    "sessionId": sessionID,
                    "configId": configID,
                    "value": selected.id
                ],
                rpcErrorCode: .permissionModeUnavailable
            )
        } else {
            method = "session/set_mode"
            result = try await requestResult(
                method: method,
                params: [
                    "sessionId": sessionID,
                    "modeId": selected.id
                ],
                rpcErrorCode: .permissionModeUnavailable
            )
        }
        let expectedConfigID = configuration.configID ?? policy.configID
        let responseConfig = try ACPModeConfigurationParser.validateModeSwitchResponse(
            result: result,
            method: method,
            expectedConfigID: expectedConfigID,
            expectedModeID: selected.id
        )
        if let responseConfig {
            _ = applyModeConfiguration(responseConfig)
        }
        modeConfiguration?.currentModeID = selected.id
        let modeIDs = modeConfiguration?.options.map(\.id) ?? []
        let observed = AgentObservedInfo(
            modes: modeIDs.isEmpty ? nil : modeIDs,
            currentMode: selected.id
        )
        let merged = (observedInfo ?? AgentObservedInfo()).merging(observed)
        observedInfo = merged
        continuation.yield(.update(.observed(merged)))
        return selected.id
    }

    /// 探测当前 Agent 的能力与可选模型：initialize + session/new（不发送 prompt）。
    public func probeObservation() async throws -> AgentObservedInfo {
        _ = try await initialize()
        _ = try await newSession(cwd: cwd, mcpServers: [])
        return observedInfo ?? AgentObservedInfo()
    }

    /// 发送单个文本块形式的 `session/prompt` 并等待完成。
    /// - Parameters:
    ///   - sessionID: `newSession` 返回的会话 id。
    ///   - text: 用户提示文本。
    /// - Returns: 包含 Agent 返回的 `stopReason` 的结果。
    /// - Throws: 响应缺少 `stopReason` 时抛出 `.protocolError`；传输/协议失败时抛出对应 `GatewayError`。
    public func prompt(sessionID: String, text: String) async throws -> PromptOutcome {
        let result = try await requestResult(
            method: "session/prompt",
            params: [
                "sessionId": sessionID,
                "prompt": [
                    [
                        "type": "text",
                        "text": text
                    ]
                ]
            ]
        )
        guard let dict = result as? [String: Any],
              let stopReason = dict["stopReason"] as? String else {
            throw protocolFailureNow("session/prompt 响应缺少 stopReason")
        }
        return PromptOutcome(stopReason: stopReason)
    }

    /// 回应对端 `session/request_permission` 请求。
    /// - Parameters:
    ///   - permissionID: PolyGate 生成的本地权限请求 id（含一次调用命名空间）。
    ///   - resolution: 选择某个 optionId 或取消该请求。
    /// - Note: 未知或已处理的 id 会被静默忽略；写帧失败不会抛出，由写入失败处理路径统一收尾。
    public func respondToPermission(permissionID: String, resolution: PermissionResolution) async {
        guard let originalID = pendingPermissionIDs.removeValue(forKey: permissionID) else {
            return
        }
        let outcome: [String: Any]
        switch resolution {
        case .selected(let optionId):
            outcome = ["outcome": "selected", "optionId": optionId]
        case .cancelled:
            outcome = ["outcome": "cancelled"]
        }
        let frame: [String: Any] = [
            "jsonrpc": "2.0",
            "id": originalID.rawValue,
            "result": ["outcome": outcome]
        ]
        _ = writeFrameLocked(frame)
    }

    /// 标记调用已取消，并尽力发送 `session/cancel` 通知。
    /// 子进程已退出、协议已失败或 stdin 已关闭时只记录取消状态，不写帧。
    public func cancel(sessionID: String) async {
        cancelRequested = true
        guard !processExited, protocolFailure == nil, !stdinClosed else { return }
        _ = writeFrameLocked([
            "jsonrpc": "2.0",
            "method": "session/cancel",
            "params": ["sessionId": sessionID]
        ])
    }
}
