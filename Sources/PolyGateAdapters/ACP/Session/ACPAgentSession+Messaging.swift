import ACPModel
import Foundation
import os
import PolyGateCore
import PolyGateDomain

extension ACPAgentSession {
    // MARK: - 请求 / 响应

    /// 发送一次 JSON-RPC 请求并等待匹配响应。
    /// - Parameters:
    ///   - method: JSON-RPC 方法名。
    ///   - params: 请求参数（JSON 值）。
    ///   - rpcErrorCode: 收到 JSON-RPC 错误时使用的错误码；为 nil 时按 `.protocolError` 映射。
    /// - Returns: 反序列化后的响应 `result`。
    /// - Throws: 已有协议/终态错误、写帧失败或收到 JSON-RPC 错误时抛出 `GatewayError`。
    func requestResult(
        method: String,
        params: JsonValue,
        rpcErrorCode: GatewayErrorCode? = nil
    ) async throws -> JsonValue {
        if let failure = protocolFailure ?? terminalError {
            throw failure
        }
        if processExited {
            throw exitError()
        }
        let id = nextRequestID
        nextRequestID += 1
        let requestID = RequestId.int(id)
        let frame: Data
        do {
            frame = try ACPWireCodec.encodeRequest(id: requestID, method: method, params: params)
        } catch {
            throw protocolFailureNow("无法编码 JSON-RPC 请求：\(SensitiveText.errorDescription(error))")
        }
        guard !frame.isEmpty else {
            throw protocolFailureNow("无法编码 JSON-RPC 请求")
        }
        let outcome: Result<JsonValue, GatewayError> = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<JsonValue, GatewayError>, Never>) in
                if let failure = self.protocolFailure ?? self.terminalError {
                    continuation.resume(returning: .failure(failure))
                    return
                }
                if Task.isCancelled {
                    continuation.resume(returning: .failure(GatewayError(code: .cancelled, message: "调用已取消")))
                    return
                }
                self.pending[requestID] = (continuation, method, rpcErrorCode)
                if !self.thenWriteFrameLocked(frame) {
                    if let entry = self.pending.removeValue(forKey: requestID) {
                        entry.continuation.resume(returning: .failure(self.exitError()))
                    }
                }
            }
        } onCancel: { [weak self] in
            Task { await self?.cancelPendingRequest(requestID) }
        }
        switch outcome {
        case .success(let result):
            return result
        case .failure(let error):
            throw error
        }
    }

    /// 调用方任务取消时移除并失败对应待决请求，避免调用方永久挂起与 pending 泄漏。
    private func cancelPendingRequest(_ id: RequestId) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.continuation.resume(returning: .failure(GatewayError(code: .cancelled, message: "调用已取消")))
    }

    /// 完成与 id 对应的成功响应；未知 id 静默忽略。
    func handleResponse(id: RequestId, result: JsonValue) {
        guard let entry = pending.removeValue(forKey: id) else {
            // 未知 id 的响应：忽略（可能已取消或超时）
            return
        }
        if entry.method == "session/prompt" {
            // prompt 响应到达：先结束事件流再通知等待方，保证协调器排空此前所有 update 的先后顺序
            finishEventsIfNeeded()
        }
        entry.continuation.resume(returning: .success(result))
    }

    /// 完成与 id 对应的 JSON-RPC 错误响应；未知 id 静默忽略。
    /// JSON-RPC 错误会按请求方法映射错误码，且 `session/prompt` 的失败同样会结束事件流。
    func handleErrorResponse(id: RequestId, error: ACPErrorPayload) {
        guard let entry = pending.removeValue(forKey: id) else {
            return
        }
        let gatewayCode: GatewayErrorCode
        if entry.method == "session/prompt" {
            gatewayCode = .agentError
        } else {
            gatewayCode = entry.rpcErrorCode ?? .protocolError
        }
        let gatewayError = GatewayError(
            code: gatewayCode,
            message: "JSON-RPC error \(error.code): \(error.message)",
            stderrTail: stderrTailOrNil()
        )
        if entry.method == "session/prompt" {
            finishEventsIfNeeded()
        }
        entry.continuation.resume(returning: .failure(gatewayError))
    }

    /// 处理响应缺少 `result` 的协议违规：仅当 id 对应待决请求时终止会话并完成该 pending；
    /// 未知 id 按既有规则忽略。
    func handleMissingResultResponse(id: RequestId, message: String) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        protocolViolation(message)
        let failure = protocolFailure ?? GatewayError(code: .protocolError, message: message)
        entry.continuation.resume(returning: .failure(failure))
    }

    // MARK: - 服务端请求 / 通知（Agent → PolyGate）

    /// 处理 Agent 发来的服务端请求；仅支持 `session/request_permission`，其余方法一律返回 `-32601`。
    func handleIncomingRequest(id: RequestId, method: String, params: JsonValue) {
        switch method {
        case "session/request_permission":
            handlePermissionRequest(id: id, params: params)
        default:
            // fs/*、terminal/* 与未知请求一律 -32601，不假装支持
            sendErrorResponse(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    /// 校验权限请求的 `options` 并生成本地权限请求事件；本地 id 带 `invocationID` 命名空间，
    /// 子会话请求额外带 child sessionId 前缀，同时保存原始 JSON-RPC id 用于应答。
    private func handlePermissionRequest(id: RequestId, params: JsonValue) {
        let paramsObject = params.objectValue ?? [:]
        let toolCall = paramsObject["toolCall"]?.objectValue
        let title = toolCall?["title"]?.stringValue
            ?? toolCall?["toolCallId"]?.stringValue
            ?? "toolCall"
        guard let rawOptionValues = paramsObject["options"]?.arrayValue, !rawOptionValues.isEmpty else {
            // 空 options 无法供人工审批，也不应登记为待决请求（否则代理等待一个没有可选项的回答）。
            sendErrorResponse(id: id, code: -32602, message: "Invalid params: options")
            return
        }
        var rawOptions: [[String: JsonValue]] = []
        rawOptions.reserveCapacity(rawOptionValues.count)
        for rawOption in rawOptionValues {
            guard let object = rawOption.objectValue else {
                sendErrorResponse(id: id, code: -32602, message: "Invalid params: options")
                return
            }
            rawOptions.append(object)
        }
        var options: [PolyGateDomain.PermissionOption] = []
        for raw in rawOptions {
            guard let optionId = raw["optionId"]?.stringValue, !optionId.isEmpty,
                  let name = raw["name"]?.stringValue else {
                sendErrorResponse(id: id, code: -32602, message: "Invalid params: options")
                return
            }
            options.append(PolyGateDomain.PermissionOption(optionId: optionId, name: name, kind: raw["kind"]?.stringValue))
        }

        let rawSessionID = paramsObject["sessionId"]?.stringValue
        var requestSessionID: String?
        if let rawSessionID, !rawSessionID.isEmpty {
            if rawSessionID == subagentOwnership.rootSessionID {
                requestSessionID = nil
            } else if subagentOwnership.isDeclaredChild(rawSessionID) {
                requestSessionID = rawSessionID
            } else {
                protocolViolation("session/request_permission 引用了未声明的子会话：\(rawSessionID)")
                return
            }
        }

        // 每个调用的 ACP 子进程都从 JSON-RPC id 0 起步，必须带 invocationID 命名空间，
        // 否则并发调用的 "perm-0" 会在 PermissionBroker / UI 中互相覆盖。
        // 子会话段使用 `child-` 前缀 + 字节长度 + 原值，避免与前缀省略时的歧义及根 id 冲突。
        let localID: String
        if let requestSessionID {
            localID = "perm-\(invocationID)-child-\(requestSessionID.utf8.count):\(requestSessionID)-\(id.wireString)"
        } else {
            localID = "perm-\(invocationID)-\(id.wireString)"
        }
        guard pendingPermissionIDs[localID] == nil else {
            protocolViolation("session/request_permission 重复的请求 id：\(id.wireString)")
            return
        }
        pendingPermissionIDs[localID] = id
        let request = PermissionRequest(
            id: localID,
            invocationID: invocationID,
            toolCallTitle: title,
            options: options,
            sessionID: requestSessionID
        )
        yieldReliableEvent(.permissionRequested(request))
    }

    /// 处理 Agent 通知；仅解析 `session/update`，将其中的 `sessionUpdate` 类型映射为会话事件。
    /// 未知通知记录调试日志后忽略；结构缺失关键字段视为协议违规。
    func handleNotification(method: String, params: JsonValue) {
        guard method == "session/update" else {
            logger.debug("ignored ACP notification \(method, privacy: .public)")
            return
        }
        guard let paramsObject = params.objectValue,
              let update = paramsObject["update"]?.objectValue,
              let kind = update["sessionUpdate"]?.stringValue else {
            protocolViolation("session/update 缺少 update/sessionUpdate 字段")
            return
        }
        let outerSessionID = paramsObject["sessionId"]?.stringValue
        guard let owner = subagentOwnership.owner(forOuterSessionID: outerSessionID) else {
            protocolViolation("session/update 引用了未声明的子会话：\(outerSessionID ?? "")")
            return
        }

        switch kind {
        case "agent_message_chunk":
            let chunk = ACPPayloadMapper.extractTextChunk(update)
            switch owner {
            case .root:
                if let chunk {
                    continuation.yield(.update(.textDelta(chunk.text)))
                    continuation.yield(.update(.messageChunk(messageID: chunk.messageID, text: chunk.text)))
                } else {
                    continuation.yield(.update(.unknown(kind: kind, summary: "非文本内容块")))
                }
            case .child(let sessionID):
                if let chunk {
                    continuation.yield(.childUpdate(
                        sessionID: sessionID,
                        update: .messageChunk(messageID: chunk.messageID, text: chunk.text)
                    ))
                } else {
                    continuation.yield(.childUpdate(
                        sessionID: sessionID,
                        update: .unknown(kind: kind, summary: "非文本内容块")
                    ))
                }
            }
        case "agent_thought_chunk":
            let chunk = ACPPayloadMapper.extractTextChunk(update)
            switch owner {
            case .root:
                if let chunk {
                    continuation.yield(.update(.thoughtChunk(messageID: chunk.messageID, text: chunk.text)))
                } else {
                    continuation.yield(.update(.unknown(kind: kind, summary: "非文本思考块")))
                }
            case .child(let sessionID):
                if let chunk {
                    continuation.yield(.childUpdate(
                        sessionID: sessionID,
                        update: .thoughtChunk(messageID: chunk.messageID, text: chunk.text)
                    ))
                } else {
                    continuation.yield(.childUpdate(
                        sessionID: sessionID,
                        update: .unknown(kind: kind, summary: "非文本思考块")
                    ))
                }
            }
        case "tool_call", "tool_call_update":
            guard let toolCallID = update["toolCallId"]?.stringValue, !toolCallID.isEmpty else {
                protocolViolation("\(kind) 缺少 toolCallId 字段")
                return
            }
            let payload = ACPPayloadMapper.mapToolCallUpdate(update)
            switch owner {
            case .root:
                continuation.yield(.update(.toolCallDetail(id: toolCallID, update: payload)))
            case .child(let sessionID):
                continuation.yield(.childUpdate(
                    sessionID: sessionID,
                    update: .toolCallDetail(id: toolCallID, update: payload)
                ))
            }
        case "plan":
            let entries = ACPPayloadMapper.mapPlanEntries(update)
            switch owner {
            case .root:
                continuation.yield(.update(.planEntries(entries)))
            case .child(let sessionID):
                continuation.yield(.childUpdate(sessionID: sessionID, update: .planEntries(entries)))
            }
        case "usage_update":
            if let usage = ACPPayloadMapper.mapUsage(update) {
                switch owner {
                case .root:
                    continuation.yield(.update(.contextUsage(
                        used: usage.used,
                        size: usage.size,
                        model: usage.model,
                        costAmount: usage.costAmount,
                        currency: usage.currency
                    )))
                case .child(let sessionID):
                    continuation.yield(.childUpdate(
                        sessionID: sessionID,
                        update: .contextUsage(
                            used: usage.used,
                            size: usage.size,
                            model: usage.model,
                            costAmount: usage.costAmount,
                            currency: usage.currency
                        )
                    ))
                }
            }
        case "notice":
            let notice = ACPPayloadMapper.mapNotice(update)
            switch owner {
            case .root:
                continuation.yield(.update(.notice(
                    severity: notice.severity,
                    title: notice.title,
                    detail: notice.detail
                )))
            case .child(let sessionID):
                continuation.yield(.childUpdate(
                    sessionID: sessionID,
                    update: .notice(severity: notice.severity, title: notice.title, detail: notice.detail)
                ))
            }
        case "config_option_update":
            switch owner {
            case .root:
                applyConfigOptionUpdate(update)
            case .child(let sessionID):
                let summary = childConfigUpdateSummary(update)
                continuation.yield(.childUpdate(
                    sessionID: sessionID,
                    update: .unknown(kind: kind, summary: summary)
                ))
            }
        case "current_mode_update":
            switch owner {
            case .root:
                applyCurrentModeUpdate(update)
            case .child(let sessionID):
                let summary = childConfigUpdateSummary(update)
                continuation.yield(.childUpdate(
                    sessionID: sessionID,
                    update: .unknown(kind: kind, summary: summary)
                ))
            }
        case "session_info_update", "available_commands_update", "user_message_chunk":
            // 这些更新不改变快照或会话条目，记录到协议帧即可。
            break
        case "session_message":
            do {
                let message = try ACPPayloadMapper.mapSessionMessage(update)
                switch owner {
                case .root:
                    continuation.yield(.update(.sessionMessage(message)))
                case .child(let sessionID):
                    continuation.yield(.childUpdate(
                        sessionID: sessionID,
                        update: .sessionMessage(message)
                    ))
                }
            } catch let error as ACPCodecError {
                protocolViolation(error.message)
                return
            } catch {
                protocolViolation("session_message 字段非法")
                return
            }
        case "session_message_chunk":
            do {
                let message = try ACPPayloadMapper.mapSessionMessageChunk(update)
                switch owner {
                case .root:
                    continuation.yield(.update(.sessionMessage(message)))
                case .child(let sessionID):
                    continuation.yield(.childUpdate(
                        sessionID: sessionID,
                        update: .sessionMessage(message)
                    ))
                }
            } catch let error as ACPCodecError {
                protocolViolation(error.message)
                return
            } catch {
                protocolViolation("session_message_chunk 缺少 content")
                return
            }
        case "subagent_update":
            let childID = update["sessionId"]?.stringValue ?? ""
            // 先校验所有权但不落库；映射失败时保持未声明状态，避免错误更新污染所有权表。
            if let errorMessage = subagentOwnership.declarationError(childID: childID, parentOwner: owner) {
                protocolViolation(errorMessage)
                return
            }
            do {
                let patch = try ACPPayloadMapper.mapSubagentUpdatePatch(update)
                if let errorMessage = subagentOwnership.declareSubagent(childID: childID, parentOwner: owner) {
                    protocolViolation(errorMessage)
                    return
                }
                let event = SubagentUpdateEvent(
                    sessionID: childID,
                    parentSessionID: subagentOwnership.parentID(for: owner),
                    patch: patch
                )
                continuation.yield(.subagentUpdate(event))
            } catch let error as ACPCodecError {
                protocolViolation(error.message)
                return
            } catch {
                protocolViolation("subagent_update 字段非法")
                return
            }
        case "state_update":
            guard case .child(let sessionID) = owner else { break }
            do {
                let patch = try ACPPayloadMapper.mapStateUpdate(update)
                continuation.yield(.childUpdate(sessionID: sessionID, update: .state(patch)))
            } catch let error as ACPCodecError {
                protocolViolation(error.message)
                return
            } catch {
                protocolViolation("state_update 缺少 state")
                return
            }
        default:
            let summary = ACPPayloadMapper.compactJSON(.object(update))
            switch owner {
            case .root:
                continuation.yield(.update(.unknown(kind: kind, summary: summary)))
            case .child(let sessionID):
                continuation.yield(.childUpdate(
                    sessionID: sessionID,
                    update: .unknown(kind: kind, summary: summary)
                ))
            }
        }
    }

    /// 根会话配置项更新：沿用既有模式/模型解析并发布 `.observed`。
    private func applyConfigOptionUpdate(_ update: [String: JsonValue]) {
        // 更新项本身已是 JsonValue；转换失败时按空配置处理（不改变快照）。
        let dict = (try? ACPWireCodec.foundationObject(from: .object(update))) as? [String: Any] ?? [:]
        let rawOptions = dict["configOptions"] as? [[String: Any]]
            ?? dict["options"] as? [[String: Any]]
            ?? []
        var parsed: AgentObservedInfo?
        if ACPModeConfigurationParser.allowsModeConfigurationParsing(policy: permissionModePolicy),
           let modeConfig = ACPModeConfigurationParser.parseModeConfiguration(
               from: rawOptions,
               policy: permissionModePolicy
           ) {
            let modeObserved = applyModeConfiguration(modeConfig)
            parsed = (parsed ?? AgentObservedInfo()).merging(modeObserved)
        }
        for option in rawOptions {
            if let modelInfo = ACPModeConfigurationParser.parseModelConfig(option) {
                modelConfigID = modelInfo.configID
                parsed = (parsed ?? AgentObservedInfo()).merging(modelInfo.info)
            }
        }
        if let parsed {
            let merged = (observedInfo ?? AgentObservedInfo()).merging(parsed)
            observedInfo = merged
            continuation.yield(.update(.observed(merged)))
        }
    }

    /// 根会话当前模式更新：沿用既有 observed 合并逻辑。
    private func applyCurrentModeUpdate(_ update: [String: JsonValue]) {
        guard let mode = update["currentModeId"]?.stringValue, !mode.isEmpty else { return }
        if modeConfiguration != nil {
            modeConfiguration?.currentModeID = mode
        }
        let observed = AgentObservedInfo(currentMode: mode)
        let merged = (observedInfo ?? AgentObservedInfo()).merging(observed)
        observedInfo = merged
        continuation.yield(.update(.observed(merged)))
    }

    /// 子会话只读配置更新摘要：不修改根配置，仅展示紧凑 JSON。
    private func childConfigUpdateSummary(_ update: [String: JsonValue]) -> String {
        let payload = ACPPayloadMapper.compactJSON(.object(update))
        return "子会话只读配置更新：\(payload)"
    }

    // MARK: - 协议帧记录

    /// 构造并发布一条协议帧：仅对发送方向脱敏，单帧超过 64 KiB 时截断。
    /// 已注册处理器时按序排队串行回调（最多保留 1024 帧），否则写入 `events` 流。
    func emitProtocolFrame(direction: ProtocolDirection, payload: Data) {
        guard let frame = ACPProtocolFrameBuilder.make(
            invocationID: invocationID,
            direction: direction,
            payload: payload
        ) else { return }
        if let protocolFrameHandler {
            // 直接回调按顺序串行发布到 EventBus：prompt 响应后事件流结束也不会丢帧（如 session/cancel）。
            frameSpool.enqueue(frame)
            if protocolForwardTask == nil {
                protocolForwardTask = Task { [weak self] in
                    while let next = await self?.nextPendingProtocolFrame() {
                        await protocolFrameHandler(next)
                    }
                }
            }
        } else {
            continuation.yield(.protocolFrame(frame))
        }
    }

    /// 可靠投递关键事件（权限请求）：缓冲已满时异步重试，直到入队或事件流结束，避免静默丢弃。
    func yieldReliableEvent(_ event: AgentSessionEvent) {
        switch continuation.yield(event) {
        case .enqueued, .terminated:
            return
        case .dropped:
            let continuation = self.continuation
            let retryID = UUID()
            let task = Task { [weak self] in
                while !Task.isCancelled {
                    switch continuation.yield(event) {
                    case .enqueued, .terminated:
                        await self?.removeDroppedEventRetryTask(id: retryID)
                        return
                    case .dropped:
                        // 会话已收尾或 actor 已释放时停止重试，避免后台任务与 continuation 无限存活。
                        if await self?.eventsFinished ?? true {
                            await self?.removeDroppedEventRetryTask(id: retryID)
                            return
                        }
                        try? await Task.sleep(for: .milliseconds(10))
                    @unknown default:
                        await self?.removeDroppedEventRetryTask(id: retryID)
                        return
                    }
                }
                await self?.removeDroppedEventRetryTask(id: retryID)
            }
            droppedEventRetryTasks[retryID] = task
        @unknown default:
            return
        }
    }

    /// 取出下一帧待转发协议帧；队列为空时结束转发任务。
    private func nextPendingProtocolFrame() -> ProtocolFrame? {
        guard let frame = frameSpool.dequeue() else {
            protocolForwardTask = nil
            return nil
        }
        return frame
    }

    /// 向 Agent 回写 JSON-RPC 错误响应；写入失败由统一写失败路径处理。
    private func sendErrorResponse(id: RequestId, code: Int, message: String) {
        do {
            let frame = try ACPWireCodec.encodeErrorResponse(id: id, code: code, message: message)
            guard !frame.isEmpty else { return }
            _ = thenWriteFrameLocked(frame)
        } catch {
            protocolViolation("无法编码 JSON-RPC 错误响应：\(SensitiveText.errorDescription(error))")
        }
    }

    // MARK: - 写帧

    /// 给已编码帧追加换行并写入；记录发送帧（脱敏与截断由协议帧构建器统一处理）。
    func thenWriteFrameLocked(_ frame: Data) -> Bool {
        var line = frame
        line.append(0x0A)
        return writeLineLocked(line)
    }

    /// 在 actor 隔离下记录发送帧，并将实际管道写入异步提交到串行 `writeQueue`。
    /// - Returns: stdin 不可用时返回 `false`；否则返回 `true`（底层写入错误另行异步处理）。
    private func writeLineLocked(_ line: Data) -> Bool {
        guard let handle = stdinHandle, !stdinClosed else { return false }
        emitProtocolFrame(direction: .send, payload: line)
        writeQueue.async { [weak self] in
            do {
                try handle.write(contentsOf: line)
            } catch {
                Task { await self?.handleWriteFailure(error) }
            }
        }
        return true
    }

    /// 处理 stdin 写入失败：标记 stdin 已关闭并记录 `.targetExited` 终态错误。
    /// 若目标进程已经退出，先给 stdout 读取任务一个很短的排空窗口，让残余帧（例如非 JSON 输出）
    /// 有机会优先触发协议违规；进程仍存活时则直接按终态收尾，避免调用方等待事件流排空直至超时。
    private func handleWriteFailure(_ error: Error) {
        logger.debug("stdin write failed: \(SensitiveText.errorDescription(error), privacy: .public)")
        guard !stdinClosed else { return }
        stdinClosed = true
        self.stdinHandle = nil
        let failure = GatewayError(
            code: .targetExited,
            message: "目标进程标准输入写入失败",
            stderrTail: stderrTailOrNil()
        )
        if terminalError == nil {
            terminalError = failure
        }
        Task { [weak self] in
            await self?.finishAfterWriteFailure()
        }
    }

    /// stdin 写失败后的收尾：短暂等待进程退出/EOF 排空，再在未出现协议违规时完成终态。
    private func finishAfterWriteFailure() async {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(300))
        while !finalized && protocolFailure == nil && exitStatus == nil && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        guard !finalized, protocolFailure == nil else { return }
        if exitStatus == nil {
            completeAfterExit()
            return
        }
        let drainDeadline = ContinuousClock.now.advanced(by: .milliseconds(300))
        while !finalized && !stdoutEOFHandled && ContinuousClock.now < drainDeadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        guard !finalized else { return }
        if !stdoutEOFHandled {
            drainStdoutAtEOF()
            guard !finalized, protocolFailure == nil else { return }
            stdoutEOFHandled = true
        }
        completeAfterExit()
    }

    /// 幂等关闭 stdin；关闭操作经 `writeQueue` 串行执行，确保排在已提交写入之后。
    func closeStdinLocked() {
        guard !stdinClosed, let handle = stdinHandle else { return }
        stdinClosed = true
        self.stdinHandle = nil
        writeQueue.async {
            try? handle.close()
        }
    }
}
