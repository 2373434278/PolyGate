import Foundation
import PolyGateDomain

extension InvocationCoordinator {
    // MARK: - 执行

    func runInvocation(invocationID id: String) async {
        guard let initial = active[id] else { return }
        let config = initial.target
        let cwd = initial.snapshot.cwd
        let prompt = initial.snapshot.prompt
        let path = initial.path
        let explicitModel: String? = initial.modelExplicit ? initial.snapshot.model : nil

        // 命令行参数可能携带 API key/token 等凭证，时间线等公开事件不输出参数原文。
        let hiddenArguments = config.arguments.isEmpty ? "" : "（\(config.arguments.count) 个参数已隐藏）"
        await publishTimeline(
            id,
            kind: .lifecycle,
            text: "启动子进程：/usr/bin/env \(config.command)\(hiddenArguments)（cwd \(cwd)）"
        )

        guard let aliveBeforeStart = active[id],
              !aliveBeforeStart.snapshot.state.isTerminal,
              !aliveBeforeStart.finalizing,
              !aliveBeforeStart.cancelling,
              aliveBeforeStart.cancelReason == nil else { return }

        // 1. 启动子进程（makeSession 返回即进程已启动）
        let session: any AgentSession
        do {
            session = try await sessionFactory.makeSession(config: config, cwd: cwd, invocationID: id)
        } catch {
            await failInvocation(invocationID: id, error: InvocationFormatting.mapError(error))
            return
        }
        if let reporter = session as? ProtocolFrameReporting {
            let publisher = events
            await reporter.setProtocolFrameHandler { frame in
                var forwarded = frame
                forwarded.invocationID = id
                await publisher.publish(.protocolFrame(forwarded))
            }
        }
        guard var inv = active[id],
              !inv.snapshot.state.isTerminal,
              !inv.finalizing,
              !inv.cancelling,
              inv.cancelReason == nil else {
            await session.forceKill()
            return
        }
        inv.session = session
        let eventStream = session.events
        let eventsTask = Task { [weak self] in
            for await event in eventStream {
                guard let self else { return }
                await self.handleSessionEvent(event, invocationID: id)
            }
        }
        inv.eventsTask = eventsTask
        // 调用超时从子进程启动开始计
        let invocationTimeout = limits.invocationTimeout
        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: invocationTimeout)
            } catch {
                return
            }
            guard let self else { return }
            await self.handleInvocationTimeout(invocationID: id)
        }
        inv.timeoutTask = timeoutTask
        active[id] = inv

        // 2. ACP initialize
        guard await transition(id, to: .initializing) else { return }
        await publishTimeline(id, kind: .lifecycle, text: "ACP initialize：protocolVersion 1，clientCapabilities {}")
        let capabilities: AgentCapabilities
        do {
            capabilities = try await session.initialize()
        } catch {
            await failInvocation(invocationID: id, error: InvocationFormatting.mapError(error))
            return
        }
        guard let afterInit = active[id], !afterInit.snapshot.state.isTerminal, !afterInit.finalizing else { return }
        guard capabilities.protocolVersion == 1 else {
            await failInvocation(
                invocationID: id,
                error: GatewayError(code: .protocolError, message: "不支持的 ACP 协议版本：\(capabilities.protocolVersion)（仅支持 1）")
            )
            return
        }

        // 3. 仅当 agentCapabilities.mcpCapabilities.http 为 true 时注入网关 MCP server 与短期 token
        var mcpServers: [MCPServerConfig] = []
        var injectedDescription = "[]"
        if capabilities.supportsHTTPMCP {
            let url = await endpoint.mcpURLString()
            if let url {
                // 在 mint 后再次校验 active：取消可能已在本段 await 期间完成 finalize/revoke。
                let stillAlive = active[id].map { !$0.snapshot.state.isTerminal && !$0.finalizing && !$0.cancelling && $0.cancelReason == nil } ?? false
                if stillAlive {
                    let token = await tokenVault.mintShortLived(invocationID: id, agentID: config.id, path: path)
                    let aliveAfterMint = active[id].map { !$0.snapshot.state.isTerminal && !$0.finalizing && !$0.cancelling && $0.cancelReason == nil } ?? false
                    if !aliveAfterMint {
                        await tokenVault.revoke(invocationID: id)
                        await publishTokenAudit(invocationID: id)
                        return
                    }
                    await publishTokenAudit(invocationID: id)
                    mcpServers = [
                        MCPServerConfig(
                            type: "http",
                            name: "polygate",
                            url: url,
                            headers: ["Authorization": "Bearer \(token)"]
                        )
                    ]
                    injectedDescription = "已注入 polygate（\(url)，Bearer 短期 token）"
                }
            }
        }

        // 4. ACP session/new
        guard await transition(id, to: .creatingSession) else {
            // transition 失败（取消/终态/非法迁移）时必须撤销已铸造的 token。
            await tokenVault.revoke(invocationID: id)
            await publishTokenAudit(invocationID: id)
            return
        }
        let modelSuffix = explicitModel.map { "，model \($0)" } ?? ""
        await publishTimeline(id, kind: .lifecycle, text: "session/new：cwd \(cwd)，mcpServers \(injectedDescription)\(modelSuffix)")
        let sessionID: String
        do {
            sessionID = try await session.newSession(cwd: cwd, mcpServers: mcpServers)
        } catch {
            await failInvocation(invocationID: id, error: InvocationFormatting.mapError(error))
            return
        }
        guard isActiveInvocation(id), var withSession = active[id] else { return }
        withSession.sessionID = sessionID
        active[id] = withSession

        // 4.2 权限模式：策略表声明支持手动审批的 Agent 必须先切到目标模式，再配置模型/发起 prompt
        if InvocationFormatting.requiresManualPermissionApproval(for: withSession.target) {
            guard let approvalConfigurable = session as? any PermissionApprovalModeConfigurable else {
                await failInvocation(
                    invocationID: id,
                    error: GatewayError(code: .permissionModeUnavailable, message: "目标 Agent 不支持手动权限审批模式")
                )
                return
            }
            let modeID: String
            do {
                modeID = try await approvalConfigurable.enableClientApprovalMode(sessionID: sessionID)
            } catch let error as GatewayError {
                let modeError: GatewayError
                if error.code == .permissionModeUnavailable {
                    modeError = error
                } else {
                    modeError = GatewayError(
                        code: .permissionModeUnavailable,
                        message: "切换手动权限审批模式失败：\(error.message)",
                        stderrTail: error.stderrTail
                    )
                }
                await failInvocation(invocationID: id, error: modeError)
                return
            } catch {
                await failInvocation(
                    invocationID: id,
                    error: GatewayError(
                        code: .permissionModeUnavailable,
                        message: "切换手动权限审批模式失败：\(error.localizedDescription)"
                    )
                )
                return
            }
            guard isActiveInvocation(id) else { return }
            await publishTimeline(id, kind: .lifecycle, text: "权限模式：mode = \(modeID)（手动审批）")
            guard isActiveInvocation(id) else { return }
        }

        // 4.5 模型配置：显式指定 → session/set_config_option；默认 → 采用 Agent 上报的 currentModel
        if let requested = explicitModel {
            let callerName: String
            if let callerID = withSession.callerAgentID,
               let caller = await registry.find(id: callerID) {
                callerName = caller.name
            } else {
                callerName = "外部调用方"
            }
            guard isActiveInvocation(id) else { return }
            guard let configurable = session as? any ModelConfigurableSession else {
                await failInvocation(
                    invocationID: id,
                    error: GatewayError(code: .modelUnavailable, message: "目标 Agent 不支持切换模型：\(requested)")
                )
                return
            }
            let observedCurrent = active[id]?.observedInfo?.currentModel
            if observedCurrent != requested {
                do {
                    try await configurable.setSessionModel(sessionID: sessionID, modelID: requested)
                } catch let error as GatewayError {
                    await failInvocation(invocationID: id, error: error)
                    return
                } catch {
                    await failInvocation(
                        invocationID: id,
                        error: GatewayError(code: .modelUnavailable, message: "切换模型失败：\(requested)")
                    )
                    return
                }
            }
            guard isActiveInvocation(id), var configured = active[id] else { return }
            configured.snapshot.model = requested
            configured.snapshot.modelExplicit = true
            configured.snapshot.updatedAt = Date()
            active[id] = configured
            await events.publish(.invocationUpdated(configured.snapshot))
            guard isActiveInvocation(id) else { return }
            await publishTimeline(
                id,
                kind: .lifecycle,
                text: "session/new：携带模型配置 model = \(requested)（\(callerName) 切换）"
            )
        } else if let current = active[id]?.observedInfo?.currentModel, !current.isEmpty {
            await applyDefaultObservedModel(current, invocationID: id)
        }

        // 5. ACP session/prompt
        guard await transition(id, to: .prompting) else { return }
        await publishTimeline(id, kind: .lifecycle, text: "session/prompt：文本块 \(InvocationFormatting.promptSummary(prompt))")
        // 发布生命周期事件期间可能已取消/收尾；此后再发 session/prompt 会让取消失效。
        guard isActiveInvocation(id) else { return }
        do {
            let outcome = try await session.prompt(sessionID: sessionID, text: prompt)
            await drainSessionEvents(for: id)
            await completeInvocation(invocationID: id, outcome: outcome)
        } catch {
            await drainSessionEvents(for: id)
            await failInvocation(invocationID: id, error: InvocationFormatting.mapError(error))
        }
    }

    /// prompt 返回前短暂等待事件流排空，保证此前的 textDelta/tool_call 等更新尽量进入快照；
    /// 事件流未按预期结束时不会无限阻塞终态迁移，超时后取消消费任务。
    private func drainSessionEvents(for id: String) async {
        guard let task = active[id]?.eventsTask else { return }
        active[id]?.eventsTask = nil
        let drained = await DrainWaiter().wait(for: task, timeout: .milliseconds(500))
        if !drained {
            task.cancel()
        }
    }

    // MARK: - 状态迁移

    /// 执行一次状态机迁移并发布快照；迁移非法时转为 `.failed`。
    /// - Returns: 迁移成功且调用仍未进入取消/收尾/终态时返回 `true`，否则返回 `false`（调用方应停止后续步骤）。
    @discardableResult
    private func transition(_ id: String, to next: InvocationState) async -> Bool {
        guard var inv = active[id],
              !inv.snapshot.state.isTerminal,
              !inv.finalizing,
              !inv.cancelling,
              inv.cancelReason == nil else { return false }
        let prior = inv.snapshot.state
        do {
            try inv.machine.transition(to: next)
        } catch {
            inv.snapshot.updatedAt = Date()
            active[id] = inv
            await failInvocation(
                invocationID: id,
                error: GatewayError(code: .protocolError, message: "非法状态迁移：\(prior.rawValue) → \(next.rawValue)")
            )
            return false
        }
        inv.snapshot.synchronizeState(from: inv.machine)
        inv.snapshot.updatedAt = Date()
        active[id] = inv
        await events.publish(.invocationUpdated(inv.snapshot))
        guard let current = active[id],
              !current.snapshot.state.isTerminal,
              !current.finalizing,
              !current.cancelling,
              current.cancelReason == nil else { return false }
        return true
    }

    // MARK: - 会话事件

    /// 将单条会话事件分派到更新、权限请求或协议帧发布。
    private func handleSessionEvent(_ event: AgentSessionEvent, invocationID id: String) async {
        switch event {
        case .update(let update):
            await handleUpdate(update, invocationID: id)
        case .permissionRequested(let request):
            await handlePermissionRequest(request, invocationID: id)
        case .protocolFrame(var frame):
            frame.invocationID = id
            await events.publish(.protocolFrame(frame))
        }
    }

    /// 把文本/思考/工具/计划/用量等会话更新写入调用快照并发布对应事件；终态后到达的更新被丢弃。
    private func handleUpdate(_ update: AgentUpdate, invocationID id: String) async {
        guard isOpenInvocation(id) else { return }
        switch update {
        case .textDelta(let delta):
            guard active[id]?.appendOutputText(delta) == true else { return }
            let deltaCount = delta.count
            active[id]?.snapshot.updatedAt = Date()
            await events.publish(.textDelta(invocationID: id, text: delta))
            if active[id]?.textDeltaTimelinePublished == false {
                active[id]?.textDeltaTimelinePublished = true
                await events.publish(.timeline(TimelineEntry(
                    invocationID: id,
                    kind: .update,
                    text: "session/update：文本块 +\(deltaCount) 字符"
                )))
            }
        case .messageChunk(let messageID, let piece):
            let existingID = active[id]?.currentMessageItemID
            let existingThread = active[id]?.currentMessageThread
            let itemID: String
            if existingID == nil || existingThread != messageID {
                itemID = "msg-\(InvocationFormatting.shortID())"
                active[id]?.currentMessageItemID = itemID
                active[id]?.currentMessageThread = messageID
                active[id]?.ensureSessionBuffer(itemID, limit: limits.maxOutputCharacters)
            } else {
                itemID = existingID!
            }
            active[id]?.currentThoughtItemID = nil
            active[id]?.currentThoughtThread = nil
            guard let text = active[id]?.appendSessionPiece(itemID, piece) else { return }
            await events.publish(.sessionItem(SessionItem(
                id: itemID,
                invocationID: id,
                kind: .message,
                text: text,
                messageID: messageID
            )))
        case .thoughtChunk(let messageID, let piece):
            let existingID = active[id]?.currentThoughtItemID
            let existingThread = active[id]?.currentThoughtThread
            let itemID: String
            if existingID == nil || existingThread != messageID {
                itemID = "thought-\(InvocationFormatting.shortID())"
                active[id]?.currentThoughtItemID = itemID
                active[id]?.currentThoughtThread = messageID
                active[id]?.ensureSessionBuffer(itemID, limit: limits.maxOutputCharacters)
            } else {
                itemID = existingID!
            }
            active[id]?.currentMessageItemID = nil
            active[id]?.currentMessageThread = nil
            guard let text = active[id]?.appendSessionPiece(itemID, piece) else { return }
            await events.publish(.sessionItem(SessionItem(
                id: itemID,
                invocationID: id,
                kind: .thought,
                text: text,
                messageID: messageID
            )))
        case .toolCallDetail(let toolID, let payload):
            guard var current = active[id], !current.snapshot.state.isTerminal, !current.finalizing else { return }
            let existing = current.toolItems[toolID]
            let base = existing ?? ToolCallDetail(id: toolID, title: "toolCall")
            let detail = base.merging(
                name: payload.name,
                title: payload.title,
                kind: payload.kind,
                status: payload.status,
                rawInput: payload.rawInput,
                rawOutput: payload.rawOutput,
                contentText: payload.contentText,
                diffPath: payload.diffPath,
                diffOld: payload.diffOld,
                diffNew: payload.diffNew,
                locations: payload.locations
            )
            current.toolItems[toolID] = detail
            current.currentMessageItemID = nil
            current.currentMessageThread = nil
            current.currentThoughtItemID = nil
            current.currentThoughtThread = nil
            active[id] = current
            await events.publish(.sessionItem(SessionItem(
                id: "tool-\(toolID)",
                invocationID: id,
                kind: .tool,
                text: detail.title,
                tool: detail
            )))
            let statusChanged = payload.status != nil && payload.status != existing?.status
            if existing == nil || statusChanged {
                var text = "tool_call \(detail.name ?? detail.title)"
                if let status = detail.status { text += "（\(status)）" }
                await publishTimeline(id, kind: .toolCall, text: text)
            }
        case .planEntries(let entries):
            let plan = entries
            await events.publish(.sessionItem(SessionItem(
                id: "plan",
                invocationID: id,
                kind: .plan,
                text: "计划更新",
                planSteps: plan
            )))
            let summary = plan.map(\.content).filter { !$0.isEmpty }.joined(separator: "；")
            await publishTimeline(id, kind: .plan, text: "plan：\(summary.isEmpty ? "计划更新" : summary)")
        case .contextUsage(let used, let size, let model, let costAmount, let currency):
            await events.publish(.contextUsage(
                invocationID: id,
                usage: ContextUsageSnapshot(
                    used: used,
                    size: size,
                    model: model,
                    costAmount: costAmount,
                    currency: currency
                )
            ))
            if let model, !model.isEmpty, let agentID = active[id]?.target.id {
                let info = AgentObservedInfo(currentModel: model)
                observedByAgent[agentID] = (observedByAgent[agentID] ?? AgentObservedInfo()).merging(info)
                await events.publish(.agentObserved(agentID: agentID, info: info))
                await applyDefaultObservedModel(model, invocationID: id)
            }
        case .observed(let info):
            guard let agentID = active[id]?.target.id else { return }
            let merged = (active[id]?.observedInfo ?? AgentObservedInfo()).merging(info)
            active[id]?.observedInfo = merged
            observedByAgent[agentID] = (observedByAgent[agentID] ?? AgentObservedInfo()).merging(info)
            await events.publish(.agentObserved(agentID: agentID, info: info))
            if let model = merged.currentModel, !model.isEmpty {
                await applyDefaultObservedModel(model, invocationID: id)
            }
        case .notice(let severity, let title, let detail):
            await events.publish(.sessionItem(SessionItem(
                id: "notice-\(InvocationFormatting.shortID())",
                invocationID: id,
                kind: .notice,
                text: title,
                noticeSeverity: severity,
                noticeDetail: detail
            )))
            await publishTimeline(id, kind: .update, text: "notice（\(severity)）：\(title)")
        case .unknown(let kind, let summary):
            await publishTimeline(id, kind: .update, text: "未知 session/update（\(kind)）：\(summary)")
        }
    }

    /// 调用是否仍处于可接收会话更新的开放状态（未终态、未开始写入终态）。
    private func isOpenInvocation(_ id: String) -> Bool {
        guard let inv = active[id] else { return false }
        return !inv.snapshot.state.isTerminal && !inv.finalizing
    }

    /// 调用总超时触发：若调用仍活动则以 `.timeout` 原因取消。
    private func handleInvocationTimeout(invocationID id: String) async {
        guard let inv = active[id], !inv.snapshot.state.isTerminal, !inv.finalizing else { return }
        await requestCancel(invocationID: id, reason: .timeout)
    }

    // MARK: - 辅助

    /// 发布一条带调用 ID 的时间线条目。
    func publishTimeline(_ id: String, kind: TimelineKind, text: String) async {
        await events.publish(.timeline(TimelineEntry(invocationID: id, kind: kind, text: text)))
    }
}

/// 有界等待：事件消费任务或超时先到者唤醒调用方；用于避免 prompt 返回后事件流不终止导致调用永久挂起。
private actor DrainWaiter {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var finished = false

    func wait(for task: Task<Void, Never>, timeout: Duration) async -> Bool {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            Task {
                await task.value
                await self.finish(true)
            }
            Task {
                do {
                    try await Task.sleep(for: timeout)
                    await self.finish(false)
                } catch {
                    // 等待被取消时视为未排空，由调用方取消事件消费任务。
                    await self.finish(false)
                }
            }
        }
    }

    private func finish(_ drained: Bool) {
        guard !finished else { return }
        finished = true
        continuation?.resume(returning: drained)
        continuation = nil
    }
}
