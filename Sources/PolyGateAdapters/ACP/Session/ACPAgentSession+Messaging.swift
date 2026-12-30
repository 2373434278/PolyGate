import Foundation
import os
import PolyGateCore
import PolyGateDomain

extension ACPAgentSession {
    // MARK: - 请求 / 响应

    /// 发送一次 JSON-RPC 请求并等待匹配响应。
    /// - Parameters:
    ///   - method: JSON-RPC 方法名。
    ///   - params: 请求参数对象。
    /// - Returns: 反序列化后的响应 `result`；`null` 结果返回 `NSNull`。
    /// - Parameter rpcErrorCode: 收到 JSON-RPC 错误时使用的错误码；为 nil 时按 `.protocolError` 映射。
    /// - Throws: 已有协议/终态错误、无法编码、写帧失败或收到 JSON-RPC 错误时抛出 `GatewayError`。
    func requestResult(method: String, params: [String: Any], rpcErrorCode: GatewayErrorCode? = nil) async throws -> Any {
        if let failure = protocolFailure ?? terminalError {
            throw failure
        }
        if processExited {
            throw exitError()
        }
        let id = nextRequestID
        nextRequestID += 1
        let frame: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        ]
        guard let line = encodeFrame(frame) else {
            throw protocolFailureNow("无法编码 JSON-RPC 请求")
        }
        let outcome: Result<Data, GatewayError> = await withCheckedContinuation { (continuation: CheckedContinuation<Result<Data, GatewayError>, Never>) in
            if let failure = self.protocolFailure ?? self.terminalError {
                continuation.resume(returning: .failure(failure))
                return
            }
            self.pending[id] = (continuation, method, rpcErrorCode)
            if !self.writeLineLocked(line) {
                if let entry = self.pending.removeValue(forKey: id) {
                    entry.continuation.resume(returning: .failure(self.exitError()))
                }
            }
        }
        switch outcome {
        case .success(let data):
            if data.isEmpty {
                return NSNull()
            }
            return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        case .failure(let error):
            throw error
        }
    }

    /// 完成与整数 id 对应的待决请求；未知 id 静默忽略。
    /// JSON-RPC 错误会按请求方法映射错误码，且 `session/prompt` 的失败同样会结束事件流。
    func handleResponse(id: JSONRPCID, dict: [String: Any]) {
        guard case .int(let numericID) = id,
              let entry = pending.removeValue(forKey: numericID) else {
            // 未知 id 的响应：忽略（可能已取消或超时）
            return
        }

        if let rawError = dict["error"], !(rawError is NSNull) {
            let errorDict = rawError as? [String: Any]
            let code = (errorDict?["code"] as? NSNumber)?.intValue ?? -32000
            let message = errorDict?["message"] as? String ?? "未知 JSON-RPC 错误"
            let gatewayCode: GatewayErrorCode
            if entry.method == "session/prompt" {
                gatewayCode = .agentError
            } else {
                gatewayCode = entry.rpcErrorCode ?? .protocolError
            }
            let error = GatewayError(
                code: gatewayCode,
                message: "JSON-RPC error \(code): \(message)",
                stderrTail: stderrTailOrNil()
            )
            entry.continuation.resume(returning: .failure(error))
            if entry.method == "session/prompt" {
                // prompt 响应到达：结束事件流，协调器排空此前所有 update 后再做终态迁移
                finishEventsIfNeeded()
            }
            return
        }

        guard let result = dict["result"] else {
            protocolViolation("JSON-RPC 响应缺少 result")
            let failure = protocolFailure ?? GatewayError(code: .protocolError, message: "JSON-RPC 响应缺少 result")
            entry.continuation.resume(returning: .failure(failure))
            return
        }

        if result is NSNull {
            entry.continuation.resume(returning: .success(Data()))
        } else if JSONSerialization.isValidJSONObject(result) || result is String || result is NSNumber,
                  let data = try? JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed]) {
            entry.continuation.resume(returning: .success(data))
        } else {
            protocolViolation("JSON-RPC result 无法序列化")
            let failure = protocolFailure ?? GatewayError(code: .protocolError, message: "JSON-RPC result 无法序列化")
            entry.continuation.resume(returning: .failure(failure))
        }
        if entry.method == "session/prompt" {
            finishEventsIfNeeded()
        }
    }

    // MARK: - 服务端请求 / 通知（Agent → PolyGate）

    /// 处理 Agent 发来的服务端请求；仅支持 `session/request_permission`，其余方法一律返回 `-32601`。
    func handleIncomingRequest(id: JSONRPCID, method: String, params: [String: Any]) {
        switch method {
        case "session/request_permission":
            handlePermissionRequest(id: id, params: params)
        default:
            // fs/*、terminal/* 与未知请求一律 -32601，不假装支持
            sendErrorResponse(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    /// 校验权限请求的 `options` 并生成本地权限请求事件；本地 id 带 `invocationID` 命名空间，
    /// 避免不同调用中相同的 `perm-0` 相互覆盖，同时保存原始 JSON-RPC id 用于应答。
    private func handlePermissionRequest(id: JSONRPCID, params: [String: Any]) {
        let toolCall = params["toolCall"] as? [String: Any]
        let title = (toolCall?["title"] as? String)
            ?? (toolCall?["toolCallId"] as? String)
            ?? "toolCall"
        guard let rawOptions = params["options"] as? [[String: Any]] else {
            sendErrorResponse(id: id, code: -32602, message: "Invalid params: options")
            return
        }
        var options: [PermissionOption] = []
        for raw in rawOptions {
            guard let optionId = raw["optionId"] as? String,
                  let name = raw["name"] as? String else { continue }
            options.append(PermissionOption(optionId: optionId, name: name, kind: raw["kind"] as? String))
        }
        // 每个调用的 ACP 子进程都从 JSON-RPC id 0 起步，必须带 invocationID 命名空间，
        // 否则并发调用的 "perm-0" 会在 PermissionBroker / UI 中互相覆盖。
        let localID = "perm-\(invocationID)-\(id.stringValue)"
        pendingPermissionIDs[localID] = id
        let request = PermissionRequest(
            id: localID,
            invocationID: invocationID,
            toolCallTitle: title,
            options: options
        )
        yieldReliableEvent(.permissionRequested(request))
    }

    /// 处理 Agent 通知；仅解析 `session/update`，将其中的 `sessionUpdate` 类型映射为会话事件。
    /// 未知通知记录调试日志后忽略；结构缺失关键字段视为协议违规。
    func handleNotification(method: String, params: [String: Any]) {
        guard method == "session/update" else {
            logger.debug("ignored ACP notification \(method, privacy: .public)")
            return
        }
        guard let update = params["update"] as? [String: Any],
              let kind = update["sessionUpdate"] as? String else {
            protocolViolation("session/update 缺少 update/sessionUpdate 字段")
            return
        }
        switch kind {
        case "agent_message_chunk":
            if let content = update["content"] as? [String: Any],
               content["type"] as? String == "text",
               let text = content["text"] as? String {
                let messageID = update["messageId"] as? String
                continuation.yield(.update(.textDelta(text)))
                continuation.yield(.update(.messageChunk(messageID: messageID, text: text)))
            } else {
                continuation.yield(.update(.unknown(kind: kind, summary: "非文本内容块")))
            }
        case "agent_thought_chunk":
            if let content = update["content"] as? [String: Any],
               content["type"] as? String == "text",
               let text = content["text"] as? String {
                let messageID = update["messageId"] as? String
                continuation.yield(.update(.thoughtChunk(messageID: messageID, text: text)))
            } else {
                continuation.yield(.update(.unknown(kind: kind, summary: "非文本思考块")))
            }
        case "tool_call", "tool_call_update":
            guard let toolCallID = update["toolCallId"] as? String else {
                protocolViolation("\(kind) 缺少 toolCallId")
                return
            }
            let contentInfo = ACPMessageContentParser.parseToolContent(update["content"] as? [[String: Any]])
            let locations = ACPMessageContentParser.parseLocations(update["locations"] as? [[String: Any]])
            let payload = ToolCallUpdatePayload(
                title: update["title"] as? String,
                name: update["name"] as? String,
                kind: update["kind"] as? String,
                status: update["status"] as? String,
                rawInput: ACPMessageContentParser.jsonText(update["rawInput"]),
                rawOutput: ACPMessageContentParser.jsonText(update["rawOutput"]),
                contentText: contentInfo.text,
                diffPath: contentInfo.diff?.path,
                diffOld: contentInfo.diff?.oldText,
                diffNew: contentInfo.diff?.newText,
                locations: locations
            )
            continuation.yield(.update(.toolCallDetail(id: toolCallID, update: payload)))
        case "plan":
            let rawEntries = update["entries"] as? [[String: Any]] ?? []
            let entries = rawEntries.map { entry in
                PlanStepInfo(
                    content: entry["content"] as? String ?? "",
                    priority: entry["priority"] as? String,
                    status: entry["status"] as? String
                )
            }
            continuation.yield(.update(.planEntries(entries)))
        case "usage_update":
            let used = (update["used"] as? NSNumber)?.intValue ?? 0
            let size = (update["size"] as? NSNumber)?.intValue ?? 0
            let meta = update["_meta"] as? [String: Any] ?? [:]
            var model: String?
            for key in meta.keys.sorted() where key.lowercased().contains("model") {
                if let value = meta[key] as? String { model = value; break }
            }
            let cost = update["cost"] as? [String: Any]
            let amount = (cost?["amount"] as? NSNumber)?.doubleValue
            let currency = cost?["currency"] as? String
            if size > 0 {
                continuation.yield(.update(.contextUsage(
                    used: used,
                    size: size,
                    model: model,
                    costAmount: amount,
                    currency: currency
                )))
            }
        case "notice":
            let severity = update["severity"] as? String ?? "info"
            let title = update["title"] as? String ?? "通知"
            let detail = update["description"] as? String
            continuation.yield(.update(.notice(severity: severity, title: title, detail: detail)))
        case "config_option_update":
            let rawOptions = update["configOptions"] as? [[String: Any]]
                ?? update["options"] as? [[String: Any]]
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
        case "current_mode_update":
            if let mode = update["currentModeId"] as? String, !mode.isEmpty {
                if modeConfiguration != nil {
                    modeConfiguration?.currentModeID = mode
                }
                let observed = AgentObservedInfo(currentMode: mode)
                let merged = (observedInfo ?? AgentObservedInfo()).merging(observed)
                observedInfo = merged
                continuation.yield(.update(.observed(merged)))
            }
        case "session_info_update", "available_commands_update",
             "user_message_chunk":
            // 这些更新不改变快照或会话条目，记录到协议帧即可。
            break
        default:
            let keys = update.keys.sorted().joined(separator: ",")
            continuation.yield(.update(.unknown(kind: kind, summary: "字段：\(keys)")))
        }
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
            Task.detached {
                while !Task.isCancelled {
                    switch continuation.yield(event) {
                    case .enqueued, .terminated:
                        return
                    case .dropped:
                        try? await Task.sleep(for: .milliseconds(10))
                    @unknown default:
                        return
                    }
                }
            }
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
    private func sendErrorResponse(id: JSONRPCID, code: Int, message: String) {
        _ = writeFrameLocked([
            "jsonrpc": "2.0",
            "id": id.rawValue,
            "error": [
                "code": code,
                "message": message
            ]
        ])
    }

    // MARK: - 写帧

    /// 将帧字典编码为单行 JSON 并追加换行；对象不合法或编码失败时返回 `nil`。
    private func encodeFrame(_ frame: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(frame),
              let data = try? JSONSerialization.data(withJSONObject: frame, options: []) else {
            logger.error("failed to encode ACP frame")
            return nil
        }
        var line = data
        line.append(0x0A)
        return line
    }

    /// 编码并写入一个 JSON-RPC 帧；编码失败返回 `false`。
    func writeFrameLocked(_ frame: [String: Any]) -> Bool {
        guard let line = encodeFrame(frame) else { return false }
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

    /// 处理 stdin 写入失败：标记 stdin 已关闭，记录 `.targetExited` 终态错误并立即结束事件流，
    /// 避免子进程未退出时调用方等待事件流排空直至超时。
    private func handleWriteFailure(_ error: Error) {
        logger.debug("stdin write failed: \(error.localizedDescription, privacy: .public)")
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
