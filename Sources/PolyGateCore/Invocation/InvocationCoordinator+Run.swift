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
            text: "启动子进程：/usr/bin/env \(config.command)\(hiddenArguments)（cwd \(cwd)）",
            isLocalizable: false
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
            await reporter.setProtocolFrameHandler { [weak self] frame in
                await self?.markInvocationActivity(id)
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
        // 调用空闲超时从子进程启动起算；每次可观察进展刷新 lastActivityAt，由监视任务按最新时间重新计算
        let invocationTimeout = limits.invocationTimeout
        inv.lastActivityAt = ContinuousClock.now
        let timeoutTask = Task { [weak self] in
            guard let self else { return }
            await self.monitorInvocationTimeout(invocationID: id, timeout: invocationTimeout)
        }
        inv.timeoutTask = timeoutTask
        active[id] = inv

        // 2. ACP initialize
        guard await transition(id, to: .initializing) else { return }
        await publishTimeline(
            id,
            kind: .lifecycle,
            text: "ACP initialize：protocolVersion 1，clientCapabilities {}",
            isLocalizable: true
        )
        let capabilities: AgentCapabilities
        do {
            capabilities = try await session.initialize()
        } catch {
            await failInvocation(invocationID: id, error: InvocationFormatting.mapError(error))
            return
        }
        markInvocationActivity(id)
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
        await publishTimeline(
            id,
            kind: .lifecycle,
            text: "session/new：cwd \(cwd)，mcpServers \(injectedDescription)\(modelSuffix)",
            isLocalizable: false
        )
        let sessionID: String
        do {
            sessionID = try await session.newSession(cwd: cwd, mcpServers: mcpServers)
        } catch {
            await failInvocation(invocationID: id, error: InvocationFormatting.mapError(error))
            return
        }
        guard isActiveInvocation(id), var withSession = active[id] else { return }
        withSession.sessionID = sessionID
        withSession.lastActivityAt = ContinuousClock.now
        active[id] = withSession

        // 4.2 审批模式：按本次调用生效的选择在 prompt 前切换；.agentDefault 不发送切换请求。
        let approvalSelection = withSession.approvalMode
        switch approvalSelection {
        case .agentDefault:
            await publishTimeline(id, kind: .lifecycle, text: "权限模式：沿用 Agent 默认（未切换）", isLocalizable: true)
        case .manual where InvocationFormatting.requiresManualPermissionApproval(for: withSession.target):
            guard let modeID = await applyApprovalMode(
                session: session,
                sessionID: sessionID,
                selection: .manual,
                unsupportedMessage: "目标 Agent 不支持手动权限审批模式",
                missingMessage: "目标 Agent 未返回手动权限审批模式",
                failurePrefix: "切换手动权限审批模式失败：",
                invocationID: id
            ) else { return }
            guard isActiveInvocation(id) else { return }
            markInvocationActivity(id)
            await publishTimeline(id, kind: .lifecycle, text: "权限模式：mode = \(modeID)（手动审批）", isLocalizable: true)
            guard isActiveInvocation(id) else { return }
        case .mode(let requestedModeID):
            guard let modeID = await applyApprovalMode(
                session: session,
                sessionID: sessionID,
                selection: .mode(requestedModeID),
                unsupportedMessage: "目标 Agent 不支持切换审批模式：\(requestedModeID)",
                missingMessage: "切换审批模式失败：目标 Agent 未返回生效的模式",
                failurePrefix: "切换审批模式失败：",
                invocationID: id
            ) else { return }
            guard isActiveInvocation(id) else { return }
            markInvocationActivity(id)
            await publishTimeline(id, kind: .lifecycle, text: "权限模式：mode = \(modeID)（自定义）", isLocalizable: true)
            guard isActiveInvocation(id) else { return }
        case .manual:
            break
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
                markInvocationActivity(id)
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
                text: "session/new：携带模型配置 model = \(requested)（\(callerName) 切换）",
                isLocalizable: true
            )
        } else if let current = active[id]?.observedInfo?.currentModel, !current.isEmpty {
            await applyDefaultObservedModel(current, invocationID: id)
        }

        // 5. ACP session/prompt
        guard await transition(id, to: .prompting) else { return }
        await publishTimeline(
            id,
            kind: .lifecycle,
            text: "session/prompt：文本块 \(InvocationFormatting.promptSummary(prompt))",
            isLocalizable: false
        )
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
        inv.lastActivityAt = ContinuousClock.now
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

    /// 将单条会话事件分派到更新、子代理事件、权限请求或协议帧发布。
    private func handleSessionEvent(_ event: AgentSessionEvent, invocationID id: String) async {
        markInvocationActivity(id)
        switch event {
        case .update(let update):
            await applyUpdate(update, owner: .root, invocationID: id)
        case .subagentUpdate(let event):
            await handleSubagentUpdate(event, invocationID: id)
        case .childUpdate(let sessionID, let update):
            await handleChildUpdate(update, sessionID: sessionID, invocationID: id)
        case .permissionRequested(let request):
            await handlePermissionRequest(request, invocationID: id)
        case .protocolFrame(var frame):
            frame.invocationID = id
            await events.publish(.protocolFrame(frame))
        }
    }

    /// 应用子代理更新 patch：首次声明创建记录，后续仅允许同父子会话内的字段 patch/clear。
    private func handleSubagentUpdate(_ event: SubagentUpdateEvent, invocationID id: String) async {
        guard isOpenInvocation(id), var inv = active[id] else { return }
        if let existing = inv.subagents[event.sessionID], existing.parentSessionID != event.parentSessionID {
            return
        }
        var record = inv.subagents[event.sessionID] ?? SubagentSessionRecord(
            id: event.sessionID,
            invocationID: id,
            parentSessionID: event.parentSessionID
        )
        applySubagentPatch(event.patch.title, to: &record.title)
        applySubagentPatch(event.patch.description, to: &record.description)
        applySubagentPatch(event.patch.capabilities, to: &record.capabilities)
        applySubagentPatch(event.patch.state, to: &record.state)
        applySubagentPatch(event.patch.cwd, to: &record.cwd)
        applySubagentPatch(event.patch.additionalDirectories, to: &record.additionalDirectories)
        record.updatedAt = Date()
        inv.subagents[event.sessionID] = record
        active[id] = inv
        await events.publish(.subagentUpdated(invocationID: id, subagent: record))
    }

    /// 处理归属于某个子会话的内部更新：状态/用量写记录，其余转为子会话流条目。
    private func handleChildUpdate(_ update: SubagentChildUpdate, sessionID: String, invocationID id: String) async {
        guard isOpenInvocation(id) else { return }
        switch update {
        case .state(let patch):
            guard var inv = active[id], var record = inv.subagents[sessionID] else { return }
            applySubagentPatch(patch, to: &record.state)
            record.updatedAt = Date()
            inv.subagents[sessionID] = record
            active[id] = inv
            await events.publish(.subagentUpdated(invocationID: id, subagent: record))
        case .contextUsage(let used, let size, let model, let costAmount, let currency):
            guard var inv = active[id], var record = inv.subagents[sessionID] else { return }
            record.contextUsage = ContextUsageSnapshot(
                used: used,
                size: size,
                model: model,
                costAmount: costAmount,
                currency: currency,
                updatedAt: Date()
            )
            record.updatedAt = Date()
            inv.subagents[sessionID] = record
            active[id] = inv
            await events.publish(.subagentUpdated(invocationID: id, subagent: record))
        case .sessionMessage(let message):
            await applySessionMessage(message, owner: .child(sessionID), invocationID: id)
        case .messageChunk(let messageID, let text):
            await applyUpdate(.messageChunk(messageID: messageID, text: text), owner: .child(sessionID), invocationID: id)
        case .thoughtChunk(let messageID, let text):
            await applyUpdate(.thoughtChunk(messageID: messageID, text: text), owner: .child(sessionID), invocationID: id)
        case .toolCallDetail(let toolID, let payload):
            await applyUpdate(.toolCallDetail(id: toolID, update: payload), owner: .child(sessionID), invocationID: id)
        case .planEntries(let entries):
            await applyUpdate(.planEntries(entries), owner: .child(sessionID), invocationID: id)
        case .notice(let severity, let title, let detail):
            await applyUpdate(.notice(severity: severity, title: title, detail: detail), owner: .child(sessionID), invocationID: id)
        case .unknown(let kind, let summary):
            await applyUpdate(.unknown(kind: kind, summary: summary), owner: .child(sessionID), invocationID: id)
        }
    }

    /// 把文本/思考/工具/计划/用量等会话更新写入调用快照并发布对应事件；终态后到达的更新被丢弃。
    /// 线程与工具合并状态按会话所有者隔离，子会话条目的 id 带 `subagent:<sessionID>:` 前缀。
    private func applyUpdate(_ update: AgentUpdate, owner: SessionStreamOwner, invocationID id: String) async {
        guard isOpenInvocation(id) else { return }
        switch update {
        case .textDelta(let delta):
            guard case .root = owner else { return }
            guard active[id]?.appendOutputText(delta) == true else { return }
            let deltaCount = delta.count
            active[id]?.snapshot.updatedAt = Date()
            await events.publish(.textDelta(invocationID: id, text: delta))
            if active[id]?.textDeltaTimelinePublished == false {
                active[id]?.textDeltaTimelinePublished = true
                await events.publish(.timeline(TimelineEntry(
                    invocationID: id,
                    kind: .update,
                    text: "session/update：文本块 +\(deltaCount) 字符",
                    isLocalizable: true
                )))
            }
        case .messageChunk(let messageID, let piece):
            guard var inv = active[id] else { return }
            let existingID = inv.streamStates[owner]?.currentMessageItemID
            let existingThread = inv.streamStates[owner]?.currentMessageThread
            let itemID: String
            if existingID == nil || existingThread != messageID {
                itemID = scopedItemID("msg-\(InvocationFormatting.shortID())", owner: owner)
                inv.mutateStreamState(owner) { state in
                    state.currentMessageItemID = itemID
                    state.currentMessageThread = messageID
                    state.currentThoughtItemID = nil
                    state.currentThoughtThread = nil
                }
                inv.ensureSessionBuffer(itemID, limit: limits.maxOutputCharacters)
            } else {
                itemID = existingID!
                inv.mutateStreamState(owner) { state in
                    state.currentThoughtItemID = nil
                    state.currentThoughtThread = nil
                }
            }
            let text = inv.appendSessionPiece(itemID, piece)
            active[id] = inv
            guard let text else { return }
            await events.publish(.sessionItem(SessionItem(
                id: itemID,
                invocationID: id,
                kind: .message,
                text: text,
                messageID: messageID,
                sessionID: childSessionID(owner)
            )))
        case .thoughtChunk(let messageID, let piece):
            guard var inv = active[id] else { return }
            let existingID = inv.streamStates[owner]?.currentThoughtItemID
            let existingThread = inv.streamStates[owner]?.currentThoughtThread
            let itemID: String
            if existingID == nil || existingThread != messageID {
                itemID = scopedItemID("thought-\(InvocationFormatting.shortID())", owner: owner)
                inv.mutateStreamState(owner) { state in
                    state.currentThoughtItemID = itemID
                    state.currentThoughtThread = messageID
                    state.currentMessageItemID = nil
                    state.currentMessageThread = nil
                }
                inv.ensureSessionBuffer(itemID, limit: limits.maxOutputCharacters)
            } else {
                itemID = existingID!
                inv.mutateStreamState(owner) { state in
                    state.currentMessageItemID = nil
                    state.currentMessageThread = nil
                }
            }
            let text = inv.appendSessionPiece(itemID, piece)
            active[id] = inv
            guard let text else { return }
            await events.publish(.sessionItem(SessionItem(
                id: itemID,
                invocationID: id,
                kind: .thought,
                text: text,
                messageID: messageID,
                sessionID: childSessionID(owner)
            )))
        case .toolCallDetail(let toolID, let payload):
            guard var current = active[id] else { return }
            var state = current.streamStates[owner] ?? SessionStreamState()
            let existing = state.toolItems[toolID]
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
            if existing == nil {
                state.toolItemOrder.append(toolID)
                if state.toolItemOrder.count > InvocationStreamRetention.maxToolItems {
                    let evicted = state.toolItemOrder.removeFirst()
                    state.toolItems.removeValue(forKey: evicted)
                }
            }
            state.toolItems[toolID] = detail
            state.currentMessageItemID = nil
            state.currentMessageThread = nil
            state.currentThoughtItemID = nil
            state.currentThoughtThread = nil
            current.streamStates[owner] = state
            active[id] = current
            await events.publish(.sessionItem(SessionItem(
                id: scopedItemID("tool-\(toolID)", owner: owner),
                invocationID: id,
                kind: .tool,
                text: detail.title,
                tool: detail,
                sessionID: childSessionID(owner)
            )))
            let statusChanged = payload.status != nil && payload.status != existing?.status
            if existing == nil || statusChanged {
                var text = "tool_call \(detail.name ?? detail.title)"
                if let status = detail.status { text += "（\(status)）" }
                await publishTimeline(id, kind: .toolCall, text: text, isLocalizable: true)
            }
        case .planEntries(let entries):
            let plan = entries
            await events.publish(.sessionItem(SessionItem(
                id: scopedItemID("plan", owner: owner),
                invocationID: id,
                kind: .plan,
                text: "计划更新",
                planSteps: plan,
                sessionID: childSessionID(owner)
            )))
            let summary = plan.map(\.content).filter { !$0.isEmpty }.joined(separator: "；")
            await publishTimeline(
                id,
                kind: .plan,
                text: "plan：\(summary.isEmpty ? "计划更新" : summary)",
                isLocalizable: false
            )
        case .contextUsage(let used, let size, let model, let costAmount, let currency):
            guard case .root = owner else { return }
            let usage = ContextUsageSnapshot(
                used: used,
                size: size,
                model: model,
                costAmount: costAmount,
                currency: currency
            )
            if var inv = active[id] {
                inv.contextUsage = usage
                active[id] = inv
            }
            await events.publish(.contextUsage(
                invocationID: id,
                usage: usage
            ))
            if let model, !model.isEmpty, let agentID = active[id]?.target.id {
                // contextUsage 的模型只是随用量的附带上报，不携带真实观测时间：
                // 沿用已有观测时间（或最旧时间），避免其处理时间晚于随后到达的 `.observed` 而误判后者陈旧。
                let info = AgentObservedInfo(
                    currentModel: model,
                    updatedAt: observedByAgent[agentID]?.updatedAt ?? .distantPast
                )
                let merged = (observedByAgent[agentID] ?? AgentObservedInfo()).merging(info)
                observedByAgent[agentID] = merged
                if var inv = active[id] {
                    inv.observedInfo = (inv.observedInfo ?? AgentObservedInfo()).merging(info)
                    active[id] = inv
                }
                await events.publish(.agentObserved(agentID: agentID, info: merged))
                await applyDefaultObservedModel(model, invocationID: id)
            }
        case .observed(let info):
            guard case .root = owner else { return }
            guard let agentID = active[id]?.target.id else { return }
            let merged = (observedByAgent[agentID] ?? AgentObservedInfo()).merging(info)
            observedByAgent[agentID] = merged
            if var inv = active[id] {
                inv.observedInfo = (inv.observedInfo ?? AgentObservedInfo()).merging(info)
                active[id] = inv
            }
            await events.publish(.agentObserved(agentID: agentID, info: merged))
            if let model = merged.currentModel, !model.isEmpty {
                await applyDefaultObservedModel(model, invocationID: id)
            }
        case .notice(let severity, let title, let detail):
            await events.publish(.sessionItem(SessionItem(
                id: scopedItemID("notice-\(InvocationFormatting.shortID())", owner: owner),
                invocationID: id,
                kind: .notice,
                text: title,
                noticeSeverity: severity,
                noticeDetail: detail,
                sessionID: childSessionID(owner)
            )))
            await publishTimeline(id, kind: .update, text: "notice（\(severity)）：\(title)", isLocalizable: false)
        case .sessionMessage(let update):
            await applySessionMessage(update, owner: owner, invocationID: id)
        case .unknown(let kind, let summary):
            let prefix: String
            if case .child(let sessionID) = owner {
                prefix = "[子会话 \(sessionID)] "
            } else {
                prefix = ""
            }
            await publishTimeline(
                id,
                kind: .update,
                text: "\(prefix)未知 session/update（\(kind)）：\(summary)",
                isLocalizable: false
            )
        }
    }

    /// 会话消息 upsert：按 owner 与 messageId 累加/替换元数据和内容块，发布同 id 覆盖的 `sessionMessage` 条目。
    private func applySessionMessage(_ update: SessionMessageUpdate, owner: SessionStreamOwner, invocationID id: String) async {
        guard isOpenInvocation(id), var inv = active[id] else { return }
        var state = inv.sessionMessages[owner]?[update.messageID] ?? SessionMessageState()
        applySubagentPatch(update.senderSessionID, to: &state.senderSessionID)
        applySubagentPatch(update.recipientSessionID, to: &state.recipientSessionID)
        applySubagentPatch(update.senderMessageID, to: &state.senderMessageID)
        applySubagentPatch(update.recipientMessageID, to: &state.recipientMessageID)
        switch update.content {
        case .unchanged:
            break
        case .replace(let blocks):
            state.replaceContent(blocks, limit: limits.maxOutputCharacters)
        case .append(let blocks):
            state.appendContent(blocks, limit: limits.maxOutputCharacters)
        }
        var messages = inv.sessionMessages[owner] ?? [:]
        messages[update.messageID] = state
        inv.sessionMessages[owner] = messages
        active[id] = inv
        let metadata = SessionMessageMetadata(
            messageID: update.messageID,
            senderSessionID: state.senderSessionID,
            recipientSessionID: state.recipientSessionID,
            senderMessageID: state.senderMessageID,
            recipientMessageID: state.recipientMessageID
        )
        await events.publish(.sessionItem(SessionItem(
            id: scopedItemID("sessionmsg-\(update.messageID)", owner: owner),
            invocationID: id,
            kind: .sessionMessage,
            text: state.renderedText,
            sessionID: childSessionID(owner),
            sessionMessage: metadata
        )))
    }

    /// 给 item id 加上子会话命名空间前缀；根会话保持原 id。
    private func scopedItemID(_ base: String, owner: SessionStreamOwner) -> String {
        switch owner {
        case .root:
            return base
        case .child(let sessionID):
            return "subagent:\(sessionID):\(base)"
        }
    }

    /// 子会话所有者对应的 sessionID；根会话返回 nil。
    private func childSessionID(_ owner: SessionStreamOwner) -> String? {
        if case .child(let sessionID) = owner { return sessionID }
        return nil
    }

    /// 将 patch 应用到可选字段。
    private func applySubagentPatch<Value: Sendable & Equatable>(
        _ patch: SubagentPatch<Value>,
        to value: inout Value?
    ) {
        switch patch {
        case .unchanged:
            break
        case .clear:
            value = nil
        case .set(let newValue):
            value = newValue
        }
    }

    /// 调用是否仍处于可接收会话更新的开放状态（未终态、未开始写入终态）。
    private func isOpenInvocation(_ id: String) -> Bool {
        guard let inv = active[id] else { return false }
        return !inv.snapshot.state.isTerminal && !inv.finalizing
    }

    /// 记录一次可观察进展，刷新空闲超时计时；已取消/收尾/终态调用不更新时间戳。
    func markInvocationActivity(_ id: String) {
        guard var inv = active[id],
              !inv.snapshot.state.isTerminal,
              !inv.finalizing,
              !inv.cancelling,
              inv.cancelReason == nil else { return }
        inv.lastActivityAt = ContinuousClock.now
        active[id] = inv
    }

    /// 空闲超时监视：距最近一次可观察进展达到 `timeout` 后以 `.timeout` 原因取消；
    /// 睡眠期间有新进展时，醒来后按最新时间戳继续等待，不重建任务。
    private func monitorInvocationTimeout(invocationID id: String, timeout: Duration) async {
        while !Task.isCancelled {
            guard let inv = active[id],
                  !inv.snapshot.state.isTerminal,
                  !inv.finalizing,
                  !inv.cancelling,
                  inv.cancelReason == nil,
                  let lastActivityAt = inv.lastActivityAt else { return }
            let remaining = ContinuousClock.now.duration(to: lastActivityAt.advanced(by: timeout))
            if remaining <= .zero {
                await requestCancel(invocationID: id, reason: .timeout)
                return
            }
            do {
                try await Task.sleep(for: remaining)
            } catch {
                return
            }
        }
    }

    // MARK: - 辅助

    /// 发布一条带调用 ID 的时间线条目；`isLocalizable` 默认 `false`（失败关闭），模板需显式开启。
    func publishTimeline(_ id: String, kind: TimelineKind, text: String, isLocalizable: Bool = false) async {
        await events.publish(.timeline(TimelineEntry(
            invocationID: id,
            kind: kind,
            text: text,
            isLocalizable: isLocalizable
        )))
    }

    /// 切换审批模式并归一化错误：不支持、未返回或切换失败统一为 `.permissionModeUnavailable` 并结束调用。
    /// - Returns: 生效的模式 id；失败时返回 `nil`（调用已进入失败收尾）。
    private func applyApprovalMode(
        session: any AgentSession,
        sessionID: String,
        selection: ApprovalMode,
        unsupportedMessage: String,
        missingMessage: String,
        failurePrefix: String,
        invocationID id: String
    ) async -> String? {
        guard let approvalConfigurable = session as? any ApprovalModeConfigurable else {
            await failInvocation(
                invocationID: id,
                error: GatewayError(code: .permissionModeUnavailable, message: unsupportedMessage)
            )
            return nil
        }
        do {
            guard let appliedModeID = try await approvalConfigurable.applyApprovalMode(
                sessionID: sessionID,
                selection: selection
            ), !appliedModeID.isEmpty else {
                throw GatewayError(code: .permissionModeUnavailable, message: missingMessage)
            }
            return appliedModeID
        } catch let error as GatewayError {
            if error.code == .permissionModeUnavailable {
                await failInvocation(invocationID: id, error: error)
            } else {
                await failInvocation(
                    invocationID: id,
                    error: GatewayError(
                        code: .permissionModeUnavailable,
                        message: "\(failurePrefix)\(error.message)",
                        stderrTail: error.stderrTail
                    )
                )
            }
            return nil
        } catch {
            await failInvocation(
                invocationID: id,
                error: GatewayError(
                    code: .permissionModeUnavailable,
                    message: "\(failurePrefix)\(error.localizedDescription)"
                )
            )
            return nil
        }
    }
}

/// 有界等待：事件消费任务或超时先到者唤醒调用方；用于避免 prompt 返回后事件流不终止导致调用永久挂起。
private actor DrainWaiter {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var finished = false
    /// 等待事件消费任务结束的排空任务；超时或提前结束时取消。
    private var drainTask: Task<Void, Never>?
    /// 超时睡眠任务；排空完成后取消。
    private var timeoutTask: Task<Void, Never>?

    func wait(for task: Task<Void, Never>, timeout: Duration) async -> Bool {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.drainTask = Task {
                await task.value
                self.finish(true)
            }
            self.timeoutTask = Task {
                do {
                    try await Task.sleep(for: timeout)
                    task.cancel()
                    self.finish(false)
                } catch {
                    // 等待被取消时视为未排空，由调用方取消事件消费任务。
                    self.finish(false)
                }
            }
        }
    }

    private func finish(_ drained: Bool) {
        guard !finished else { return }
        finished = true
        let drain = drainTask
        let timeout = timeoutTask
        drainTask = nil
        timeoutTask = nil
        if drained {
            timeout?.cancel()
        } else {
            drain?.cancel()
        }
        continuation?.resume(returning: drained)
        continuation = nil
    }
}
