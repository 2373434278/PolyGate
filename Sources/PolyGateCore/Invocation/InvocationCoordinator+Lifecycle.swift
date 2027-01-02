import Foundation
import os
import PolyGateDomain

/// 终态调用历史写入失败日志；不打断调用收尾流程。
private let historyLogger = Logger(subsystem: "dev.polygate.app", category: "call-history")

extension InvocationCoordinator {
    // MARK: - 取消 / 失败 / 完成

    /// 以 `.parentCancelled` 原因取消所有仍活动的直接子调用（各自继续级联后代）。
    private func cancelChildren(of id: String) async {
        let childIDs = active.values
            .filter { $0.parentID == id && !$0.snapshot.state.isTerminal && !$0.finalizing && !$0.cancelling }
            .map(\.id)
            .sorted()
        await withTaskGroup(of: Void.self) { group in
            for childID in childIDs {
                group.addTask { await self.requestCancel(invocationID: childID, reason: .parentCancelled) }
            }
        }
    }

    /// 统一取消入口：记录原因与 `cancelling` 标志，按“先子后代、再待决权限、再会话 cancel、最后终态”顺序执行。
    /// 重入或调用已终态/收尾时为空操作。
    func requestCancel(invocationID id: String, reason: InvocationCancelReason) async {
        guard var inv = active[id], !inv.snapshot.state.isTerminal, !inv.finalizing else { return }
        if inv.cancelling { return }
        let effectiveReason = inv.cancelReason ?? reason
        if inv.cancelReason == nil {
            inv.cancelReason = effectiveReason
        }
        inv.cancelling = true
        active[id] = inv

        // 1. 先对全部活动后代执行同样取消（自底向上；直接子调用各自继续级联）
        await cancelChildren(of: id)

        guard let stillActive = active[id], !stillActive.snapshot.state.isTerminal, !stillActive.finalizing else { return }

        // 2. 未决权限以 cancelled 结束
        await cancelPendingPermissions(for: id)

        // 3. 先发 ACP session/cancel 通知
        if let session = active[id]?.session, let sessionID = active[id]?.sessionID {
            await session.cancel(sessionID: sessionID)
        }

        // 4. 自身进入终态（会话关闭由 finalize 异步执行：等 2 秒 → stdin.close → 1 秒 → terminate → 1 秒 → kill）
        let (terminalState, terminalError) = cancelOutcome(for: effectiveReason)
        await finalize(invocationID: id, state: terminalState, stopReason: nil, error: terminalError)
    }

    /// 把取消原因映射为最终状态与对外错误（超时为 `.failed`，其余取消为 `.cancelled`）。
    private func cancelOutcome(for reason: InvocationCancelReason) -> (InvocationState, GatewayError) {
        switch reason {
        case .timeout:
            return (
                .failed,
                GatewayError(code: .timeout, message: "调用超时（\(InvocationFormatting.secondsText(limits.invocationTimeout)) 秒无进展）")
            )
        case .permissionTimeout:
            return (
                .cancelled,
                GatewayError(
                    code: .cancelled,
                    message: "权限等待超时（\(InvocationFormatting.secondsText(limits.permissionTimeout)) 秒），按取消处理"
                )
            )
        case .invalidPermissionOption:
            return (.cancelled, GatewayError(code: .cancelled, message: "权限选项无效，按取消处理"))
        case .userCancelled:
            return (.cancelled, GatewayError(code: .cancelled, message: "调用已取消"))
        case .parentCancelled:
            return (.cancelled, GatewayError(code: .cancelled, message: "上级调用已取消"))
        case .shutdown:
            return (.cancelled, GatewayError(code: .cancelled, message: "App 退出，调用已取消"))
        }
    }

    /// 将活动调用以失败收尾；若已进入取消流程则交给取消流程决定终态，避免重复 finalize。
    func failInvocation(invocationID id: String, error: GatewayError) async {
        guard let inv = active[id], !inv.snapshot.state.isTerminal, !inv.finalizing else { return }
        if inv.cancelling {
            // 取消流程正在收尾，由 requestCancel 决定终态。
            return
        }
        await cancelChildren(of: id)
        // cancelChildren 挂起期间可能已由 requestCancel 启动取消流程；必须以最新活动条目为准。
        guard let current = active[id], !current.snapshot.state.isTerminal, !current.finalizing else { return }
        if current.cancelling { return }
        if let reason = current.cancelReason {
            // 已记录取消原因但取消流程尚未启动：按取消原因落终态，避免调用永久停留在活动状态。
            let (state, cancelError) = cancelOutcome(for: reason)
            await finalize(invocationID: id, state: state, stopReason: nil, error: cancelError)
            return
        }
        await finalize(invocationID: id, state: .failed, stopReason: nil, error: error)
    }

    /// 依据 prompt 结果完成调用：已取消/超时优先按取消原因落终态，
    /// Agent 返回 cancelled 视为取消，其余仅在 `prompting` 状态标记 completed。
    func completeInvocation(invocationID id: String, outcome: PromptOutcome) async {
        guard var inv = active[id], !inv.snapshot.state.isTerminal, !inv.finalizing, !inv.cancelling else { return }
        if let reason = inv.cancelReason {
            // 取消/超时已在进行，按取消原因落终态（不误判为 completed）
            await cancelChildren(of: id)
            let (state, error) = cancelOutcome(for: reason)
            await finalize(invocationID: id, state: state, stopReason: nil, error: error)
            return
        }
        let stopReason = outcome.stopReason.lowercased()
        if stopReason == "cancelled" || stopReason == "canceled" {
            let error = GatewayError(
                code: .cancelled,
                message: "调用已取消（Agent 返回 stopReason: cancelled）"
            )
            await cancelChildren(of: id)
            if inv.machine.state == .prompting || inv.machine.state == .waitingForPermission {
                await finalize(invocationID: id, state: .cancelled, stopReason: nil, error: error)
            } else {
                await failInvocation(invocationID: id, error: error)
            }
            return
        }
        // 多待决权限场景下 Agent 可能在其它的权限仍待处理时结束本轮：先迁回 prompting，
        // 再由 finalize 取消剩余权限，避免合法完成被误判为协议错误。
        if inv.machine.state == .waitingForPermission {
            do {
                try inv.machine.transition(to: .prompting)
            } catch {
                await failInvocation(
                    invocationID: id,
                    error: GatewayError(code: .protocolError, message: "非法状态迁移：waitingForPermission → prompting")
                )
                return
            }
            inv.snapshot.synchronizeState(from: inv.machine)
            inv.snapshot.updatedAt = Date()
            active[id] = inv
            guard isActiveInvocation(id) else { return }
        }
        guard inv.machine.state == .prompting else {
            await failInvocation(
                invocationID: id,
                error: GatewayError(
                    code: .protocolError,
                    message: "非法状态迁移：\(inv.snapshot.state.rawValue) → completed"
                )
            )
            return
        }
        await cancelChildren(of: id)
        await finalize(invocationID: id, state: .completed, stopReason: outcome.stopReason, error: nil)
    }

    /// 写入终态并结束调用的唯一出口：先保留快照与结果、撤销 token 并移出 `active`，
    /// 再取消权限任务、淘汰过老的终态根、广播事件、唤醒等待者并异步关闭会话。
    /// 取消/收尾中的重复调用为空操作；非法状态迁移回退为 `.failed`。
    private func finalize(
        invocationID id: String,
        state: InvocationState,
        stopReason: String?,
        error: GatewayError?
    ) async {
        guard var inv = active[id], !inv.snapshot.state.isTerminal, !inv.finalizing else { return }
        inv.finalizing = true
        active[id] = inv

        let priorState = inv.snapshot.state
        var finalState = state
        var finalError = error
        do {
            try inv.machine.transition(to: state)
        } catch {
            // 非法迁移也必须进入终态并完成后续清理；直接以 `.failed` 状态机构建，避免调用永久卡在 finalizing。
            inv.machine = InvocationStateMachine(initial: .failed)
            finalState = .failed
            finalError = GatewayError(
                code: .protocolError,
                message: "非法状态迁移：\(priorState.rawValue) → \(state.rawValue)"
            )
        }

        inv.snapshot.synchronizeState(from: inv.machine)
        inv.snapshot.output = inv.output.text
        inv.snapshot.stopReason = finalState == .completed ? (stopReason ?? "end_turn") : nil
        inv.snapshot.error = (finalState == .failed || finalState == .cancelled) ? finalError : nil
        let now = Date()
        inv.snapshot.updatedAt = now
        inv.snapshot.finishedAt = now

        inv.timeoutTask?.cancel()
        inv.timeoutTask = nil
        let eventsTask = inv.eventsTask
        inv.eventsTask = nil
        let session = inv.session
        inv.session = nil
        let permissionTasks = inv.permissionTasks
        inv.permissionTasks = [:]
        let pendingIDs = inv.pendingPermissionIDs.sorted()
        let pendingRequests = inv.pendingPermissionRequests
        inv.pendingPermissionIDs = []
        inv.pendingPermissionRequests = [:]

        // 在 token 撤销/审计等 await 之前写回终态状态，避免 snapshot()/allSnapshots() 观察到旧的非终态副本。
        active[id] = inv

        let snapshot = inv.snapshot
        let result: Result<AgentCallResult, GatewayError>
        if finalState == .completed {
            result = .success(AgentCallResult(
                invocationID: id,
                text: snapshot.output,
                stopReason: snapshot.stopReason ?? "end_turn"
            ))
        } else {
            result = .failure(finalError ?? GatewayError(code: .cancelled, message: "调用已结束"))
        }
        // 先发布终态结果到保留区，再执行撤销/清理：避免 snapshot()/waitForResult() 在 await 窗口丢失终态。
        retained[id] = snapshot
        results[id] = result
        // 以有效根登记根树：父快照缺失时当前调用即根，父调用仍活动时归属父根，避免把终态子调用当成根。
        let effectiveRoot = effectiveRootID(for: id)
        if effectiveRoot == id, !retainedRootOrder.contains(id) {
            retainedRootOrder.append(id)
        }

        // 先撤销短期 token 再移出 active，关闭“认证已通过但父调用刚结束”的窗口。
        await tokenVault.revoke(invocationID: id)
        await publishTokenAudit(invocationID: id)
        active.removeValue(forKey: id)
        modelSwitchSequence.removeValue(forKey: id)

        for task in permissionTasks.values { task.cancel() }
        for pid in pendingIDs {
            await session?.respondToPermission(permissionID: pid, resolution: .cancelled)
            await permissions.resolve(permissionID: pid, resolution: .cancelled)
        }
        if !pendingIDs.isEmpty {
            await permissions.cancel(invocationID: id)
        }

        // 保留终态快照；超过上限淘汰最老终态根树
        if effectiveRoot == id {
            await evictOldRootsIfNeeded()
        }

        for pid in pendingIDs {
            let request = pendingRequests[pid] ?? PermissionRequest(
                id: pid,
                invocationID: id,
                toolCallTitle: "权限请求",
                options: []
            )
            await publishPermissionSessionItem(request, resolution: .cancelled)
            await events.publish(.permissionResolved(permissionID: pid, invocationID: id, resolution: .cancelled))
        }
        let terminalSnapshot = retained[id] ?? snapshot
        await events.publish(.invocationUpdated(terminalSnapshot))

        let terminalText: String
        switch finalState {
        case .completed:
            terminalText = "调用完成"
        case .cancelled:
            terminalText = "调用取消：\(finalError?.code.rawValue ?? "CANCELLED")"
        default:
            terminalText = "调用失败：\(finalError?.code.rawValue ?? "AGENT_ERROR")"
        }
        await events.publish(.timeline(TimelineEntry(
            invocationID: id,
            kind: finalState == .completed ? .lifecycle : .error,
            text: terminalText,
            isLocalizable: true
        )))

        // 终态结果与事件已完整发布后再唤醒等待者，且不等待同步历史落盘（JSONL 重写可能阻塞磁盘 I/O）。
        if let pendingWaiters = waiters.removeValue(forKey: id) {
            for waiter in pendingWaiters {
                waiter.resume(returning: result)
            }
        }

        if let record = CallHistoryRecord(
            snapshot: terminalSnapshot,
            targetAgentName: inv.target.name,
            usage: inv.contextUsage
        ) {
            do {
                try await history.append(record)
            } catch {
                historyLogger.error("调用历史写入失败 invocation=\(id) error=\(SensitiveText.errorDescription(error))")
            }
        }

        scheduleCleanup(invocationID: id, session: session, eventsTask: eventsTask)
    }

    /// 终态根树超过 `limits.finishedRootLimit` 时按加入顺序淘汰最老根树（跳过仍有活动后代的根）。
    private func evictOldRootsIfNeeded() async {
        while retainedRootOrder.count > limits.finishedRootLimit {
            let oldestRoot = retainedRootOrder.removeFirst()
            guard retained[oldestRoot] != nil else { continue }
            let activeRoots = Set(active.keys.map { effectiveRootID(for: $0) })
            if activeRoots.contains(oldestRoot) {
                // 活动调用永不被淘汰（理论上终态根不应有活动后代，这里保守跳过）。
                retainedRootOrder.append(oldestRoot)
                break
            }
            let treeIDs = retained.keys.filter { effectiveRootID(for: $0) == oldestRoot }.sorted()
            for tid in treeIDs {
                retained.removeValue(forKey: tid)
                results.removeValue(forKey: tid)
            }
            if !treeIDs.isEmpty {
                await events.publish(.cleared(invocationIDs: treeIDs))
            }
        }
    }

    // MARK: - 会话清理

    /// 异步关闭会话并取消事件流任务；会话关闭完成后从 `cleanupTasks`/`sessionsClosing` 移除。
    func scheduleCleanup(
        invocationID id: String,
        session: (any AgentSession)?,
        eventsTask: Task<Void, Never>?
    ) {
        guard let session else {
            eventsTask?.cancel()
            return
        }
        sessionsClosing[id] = session
        let task = Task { [weak self] in
            await session.shutdown()
            eventsTask?.cancel()
            await self?.cleanupDidFinish(invocationID: id)
        }
        cleanupTasks[id] = task
    }

    /// 清理任务完成回调：释放该调用在关闭集合中的登记。
    func cleanupDidFinish(invocationID id: String) {
        cleanupTasks.removeValue(forKey: id)
        sessionsClosing.removeValue(forKey: id)
    }
}
