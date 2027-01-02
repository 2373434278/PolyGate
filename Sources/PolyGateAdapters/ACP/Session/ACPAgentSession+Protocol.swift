import ACPModel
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

    /// ACP v1 `initialize` 请求参数。
    /// 显式声明 v1 与 subagents opt-in；不声明 fs/terminal，也不使用会补默认 `terminal:false` 的 SDK 类型。
    static let initializeParams: JsonValue = .object([
        "protocolVersion": .int(1),
        "clientCapabilities": .object([
            "subagents": .object([:])
        ]),
        "clientInfo": .object([
            "name": .string("PolyGate"),
            "version": .string(AppVersion.currentVersionString)
        ])
    ])

    /// 执行 ACP v1 `initialize` 握手，声明 PolyGate 客户端信息并协商协议版本。
    /// - Returns: 协议版本为 1 且包含是否支持 HTTP MCP 的 `AgentCapabilities`。
    /// - Throws: 响应非对象、缺少 `protocolVersion` 或版本不为 1 时抛出 `.protocolError`；
    ///   同时会把观察到的 Agent 信息合并进 `observedInfo` 并发出 `.observed` 事件。
    public func initialize() async throws -> PolyGateDomain.AgentCapabilities {
        let result = try await requestResult(method: "initialize", params: Self.initializeParams)
        guard let dict = result.objectValue else {
            throw protocolFailureNow("initialize 响应不是 JSON 对象")
        }
        guard let version = dict["protocolVersion"]?.intValue else {
            throw protocolFailureNow("initialize 响应缺少 protocolVersion")
        }
        guard version == 1 else {
            throw protocolFailureNow("不支持的 ACP 协议版本：\(version)（仅支持 1）")
        }
        let agentCapabilities = dict["agentCapabilities"]?.objectValue
        let mcpCapabilities = agentCapabilities?["mcpCapabilities"]?.objectValue
        let promptCapabilities = agentCapabilities?["promptCapabilities"]?.objectValue
        let supportsHTTP = mcpCapabilities?["http"]?.boolValue ?? false
        let agentInfo = dict["agentInfo"]?.objectValue
        let observed = AgentObservedInfo(
            supportsHTTPMCP: supportsHTTP,
            promptImage: promptCapabilities?["image"]?.boolValue,
            embeddedContext: promptCapabilities?["embeddedContext"]?.boolValue,
            loadSession: agentCapabilities?["loadSession"]?.boolValue,
            protocolVersion: version,
            agentName: agentInfo?["name"]?.stringValue,
            agentVersion: agentInfo?["version"]?.stringValue
        )
        let merged = (observedInfo ?? AgentObservedInfo()).merging(observed)
        observedInfo = merged
        continuation.yield(.update(.observed(merged)))
        return PolyGateDomain.AgentCapabilities(protocolVersion: version, supportsHTTPMCP: supportsHTTP)
    }

    /// 调用 `session/new` 创建 ACP 会话。
    /// - Parameters:
    ///   - cwd: 会话工作目录。
    ///   - mcpServers: 注入给 Agent 的 MCP 服务器列表；请求中的 `headers` 按键排序并编码为 ACP v1 的
    ///     `{name, value}` 数组。
    /// - Returns: 非空的 ACP `sessionId`。
    /// - Throws: 响应缺少或为空 `sessionId` 时抛出 `.protocolError`；成功后解析 modes/模型配置并发布 `.observed`。
    public func newSession(cwd: String, mcpServers: [MCPServerConfig]) async throws -> String {
        let serverValues: [JsonValue] = try mcpServers.map { server in
            let sortedHeaders = server.headers.sorted { $0.key < $1.key }
            if server.type == "http" {
                let httpServer = McpServer.http(HttpMcpServer(
                    name: server.name,
                    url: server.url,
                    headers: sortedHeaders.map { HttpHeader(name: $0.key, value: $0.value) }
                ))
                return try ACPWireCodec.jsonValue(httpServer)
            }
            // 非 http 类型保持既有域契约允许的原始对象编码。
            return .object([
                "type": .string(server.type),
                "name": .string(server.name),
                "url": .string(server.url),
                "headers": .array(sortedHeaders.map { header in
                    .object([
                        "name": .string(header.key),
                        "value": .string(header.value)
                    ])
                })
            ])
        }
        let params: JsonValue = .object([
            "cwd": .string(cwd),
            "mcpServers": .array(serverValues)
        ])
        let result = try await requestResult(method: "session/new", params: params)
        guard let resultObject = result.objectValue,
              let sessionID = resultObject["sessionId"]?.stringValue,
              !sessionID.isEmpty else {
            throw protocolFailureNow("session/new 响应缺少 sessionId")
        }
        // 新会话开始时清空会话级配置并保留 initialize 学到的 Agent 级能力，避免复用旧会话的模式/模型快照。
        modeConfiguration = nil
        modelConfigID = "model"
        observedInfo = AgentObservedInfo(
            supportsHTTPMCP: observedInfo?.supportsHTTPMCP,
            promptImage: observedInfo?.promptImage,
            embeddedContext: observedInfo?.embeddedContext,
            loadSession: observedInfo?.loadSession,
            protocolVersion: observedInfo?.protocolVersion,
            agentName: observedInfo?.agentName,
            agentVersion: observedInfo?.agentVersion
        )
        subagentOwnership.setRootSessionID(sessionID)
        let dict = (try? ACPWireCodec.foundationObject(from: result)) as? [String: Any] ?? [:]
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
            // `merging` 只接受 `updatedAt` 不早于接收者的入参，必须把较晚构造的模型段合并进较早构造的模式段。
            observed = modeObserved.merging(observed)
        }
        let merged = (observedInfo ?? AgentObservedInfo()).merging(observed)
        observedInfo = merged
        continuation.yield(.update(.observed(merged)))
        return sessionID
    }

    /// ACP `session/set_config_option`：切换当前会话模型（仅本次会话生效）。
    public func setSessionModel(sessionID: String, modelID: String) async throws {
        let request = SetSessionConfigOptionRequest(
            sessionId: SessionId(value: sessionID),
            configId: SessionConfigId(value: modelConfigID),
            value: .string(modelID)
        )
        let result = try await requestResult(
            method: "session/set_config_option",
            params: try ACPWireCodec.jsonValue(request),
            rpcErrorCode: .modelUnavailable
        )
        let expectedModelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let dict = result.objectValue.flatMap {
            (try? ACPWireCodec.foundationObject(from: .object($0))) as? [String: Any]
        }
        guard let dict,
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
        if effective.currentModeID == nil, let retained = modeConfiguration?.currentModeID {
            // 仅当新配置仍包含该模式（或本次未上报选项列表）时才沿用，避免发布不属于当前选项集的当前模式。
            if effective.options.isEmpty || effective.options.contains(where: { $0.id == retained }) {
                effective.currentModeID = retained
            }
        }
        modeConfiguration = effective
        let options = effective.options.map { ApprovalModeOption(id: $0.id, name: $0.name) }
        return AgentObservedInfo(
            modes: effective.options.isEmpty ? nil : effective.options.map(\.id),
            modeOptions: options.isEmpty ? nil : options,
            currentMode: effective.currentModeID
        )
    }

    /// 按选择切换当前会话的审批/权限模式，并返回实际生效的模式 id。
    ///
    /// `.agentDefault` 不发送任何 ACP 请求并返回 nil；`.manual` 仅对策略表声明支持手动审批的 Agent 生效；
    /// `.mode(id)` 切换到 Agent 在 `configOptions`/`modes` 中上报的指定模式。
    public func applyApprovalMode(sessionID: String, selection: ApprovalMode) async throws -> String? {
        switch selection {
        case .agentDefault:
            return nil
        case .manual:
            guard let policy = permissionModePolicy,
                  policy.requiresManualApprovalMode,
                  let expectedModeID = policy.modeID else {
                throw GatewayError(
                    code: .permissionModeUnavailable,
                    message: "目标 Agent 不支持手动权限审批模式"
                )
            }
            if let versionError = ACPModeConfigurationParser.approvalModeVersionError(policy: policy, observedInfo: observedInfo) {
                throw versionError
            }
            return try await switchApprovalMode(
                sessionID: sessionID,
                selection: .manual,
                expectedModeID: expectedModeID,
                policy: policy
            )
        case .mode(let rawModeID):
            let modeID = rawModeID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !modeID.isEmpty else {
                throw GatewayError(
                    code: .permissionModeUnavailable,
                    message: "审批模式不能为空"
                )
            }
            if let versionError = ACPModeConfigurationParser.approvalModeVersionError(
                policy: permissionModePolicy,
                selection: .mode(modeID),
                observedInfo: observedInfo
            ) {
                throw versionError
            }
            return try await switchApprovalMode(
                sessionID: sessionID,
                selection: .mode(modeID),
                expectedModeID: modeID,
                policy: permissionModePolicy
            )
        }
    }

    /// 执行 ACP 模式切换请求并校验响应；供 `.manual` 与 `.mode(id)` 共用。
    private func switchApprovalMode(
        sessionID: String,
        selection: ApprovalMode,
        expectedModeID: String,
        policy: PermissionModePolicy?
    ) async throws -> String {
        guard let configuration = modeConfiguration,
              let selected = ACPModeConfigurationParser.approvalModeOption(
                  in: configuration.options,
                  expectedModeID: expectedModeID
              ) else {
            let message = selection == .manual
                ? "目标 Agent 未提供手动权限审批模式 \(expectedModeID)"
                : "目标 Agent 未提供审批模式 \(expectedModeID)"
            throw GatewayError(code: .permissionModeUnavailable, message: message)
        }
        let method: String
        let params: JsonValue
        if let configID = configuration.configID, !configID.isEmpty {
            method = "session/set_config_option"
            params = try ACPWireCodec.jsonValue(SetSessionConfigOptionRequest(
                sessionId: SessionId(value: sessionID),
                configId: SessionConfigId(value: configID),
                value: .string(selected.id)
            ))
        } else {
            method = "session/set_mode"
            params = try ACPWireCodec.jsonValue(SetSessionModeRequest(
                sessionId: SessionId(value: sessionID),
                modeId: SessionModeId(value: selected.id)
            ))
        }
        let result = try await requestResult(
            method: method,
            params: params,
            rpcErrorCode: .permissionModeUnavailable
        )
        let expectedConfigID = configuration.configID ?? policy?.configID
        let responseConfig = try ACPModeConfigurationParser.validateModeSwitchResponse(
            result: try ACPWireCodec.foundationObject(from: result),
            method: method,
            expectedConfigID: expectedConfigID,
            expectedModeID: selected.id
        )
        if let responseConfig {
            _ = applyModeConfiguration(responseConfig)
        }
        modeConfiguration?.currentModeID = selected.id
        let options = (modeConfiguration?.options ?? []).map { ApprovalModeOption(id: $0.id, name: $0.name) }
        let observed = AgentObservedInfo(
            modes: options.isEmpty ? nil : options.map(\.id),
            modeOptions: options.isEmpty ? nil : options,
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
        let request = PromptRequest(
            sessionId: SessionId(value: sessionID),
            prompt: [.text(TextContent(text: text))]
        )
        let result = try await requestResult(
            method: "session/prompt",
            params: try ACPWireCodec.jsonValue(request)
        )
        guard let stopReason = result.objectValue?["stopReason"]?.stringValue else {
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
        let outcome: RequestPermissionOutcome
        switch resolution {
        case .selected(let optionId):
            outcome = .selected(PermissionOptionId(value: optionId))
        case .cancelled:
            outcome = .cancelled
        }
        let response = RequestPermissionResponse(outcome: outcome)
        do {
            let frame = try ACPWireCodec.encodeResponse(
                id: originalID,
                result: try ACPWireCodec.jsonValue(response)
            )
            _ = thenWriteFrameLocked(frame)
        } catch {
            protocolViolation("无法编码权限响应：\(SensitiveText.errorDescription(error))")
        }
    }

    /// 标记调用已取消，并尽力发送 `session/cancel` 通知。
    /// 子进程已退出、协议已失败或 stdin 已关闭时只记录取消状态，不写帧。
    public func cancel(sessionID: String) async {
        cancelRequested = true
        guard !processExited, protocolFailure == nil, !stdinClosed else { return }
        _ = sendCancelNotificationLocked(sessionID: sessionID)
    }

    /// 仅取消指定子代理会话：不设置根取消标志、不结束事件流、不改变根调用状态。
    public func cancelSubagent(sessionID: String) async {
        guard !processExited, protocolFailure == nil, !stdinClosed else { return }
        _ = sendCancelNotificationLocked(sessionID: sessionID)
    }

    private func sendCancelNotificationLocked(sessionID: String) -> Bool {
        do {
            let params = try ACPWireCodec.jsonValue(
                CancelNotification(sessionId: SessionId(value: sessionID))
            )
            let frame = try ACPWireCodec.encodeNotification(method: "session/cancel", params: params)
            return thenWriteFrameLocked(frame)
        } catch {
            protocolViolation("无法编码 session/cancel 通知：\(SensitiveText.errorDescription(error))")
            return false
        }
    }
}
