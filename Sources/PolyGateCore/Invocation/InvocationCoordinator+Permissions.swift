import Foundation
import PolyGateDomain

extension InvocationCoordinator {
    // MARK: - 权限

    /// 处理 Agent 发来的权限请求：登记为待决并迁移到 `waitingForPermission`。
    /// 仅允许在 `prompting`/`waitingForPermission` 状态处理；重复 ID 或其它状态的请求一律精确回复 `cancelled`。
    func handlePermissionRequest(_ rawRequest: PermissionRequest, invocationID id: String) async {
        let request = PermissionRequest(
            id: rawRequest.id,
            invocationID: id,
            toolCallTitle: rawRequest.toolCallTitle,
            options: rawRequest.options,
            sessionID: rawRequest.sessionID
        )
        guard var inv = active[id],
              !inv.snapshot.state.isTerminal,
              !inv.finalizing,
              !inv.cancelling,
              inv.cancelReason == nil else {
            await rejectPermissionRequest(request, invocationID: id)
            return
        }
        guard !inv.pendingPermissionIDs.contains(request.id) else {
            await rejectPermissionRequest(request, invocationID: id)
            return
        }
        switch inv.machine.state {
        case .prompting:
            do {
                try inv.machine.transition(to: .waitingForPermission)
            } catch {
                await rejectPermissionRequest(request, invocationID: id)
                return
            }
        case .waitingForPermission:
            // 同一调用内可以有多个并发待处理权限：保持 waitingForPermission，仅追加 pending。
            break
        default:
            // 其它状态收到权限请求：不猜测、不默认允许，精确回 cancelled。
            await rejectPermissionRequest(request, invocationID: id)
            return
        }
        inv.snapshot.synchronizeState(from: inv.machine)
        inv.snapshot.updatedAt = Date()
        inv.pendingPermissionIDs.insert(request.id)
        inv.pendingPermissionRequests[request.id] = request
        active[id] = inv

        await events.publish(.invocationUpdated(inv.snapshot))
        guard isActiveInvocation(id) else { return }
        await events.publish(.timeline(TimelineEntry(
            invocationID: id,
            kind: .permission,
            text: "session/request_permission：\(request.toolCallTitle)（\(request.options.count) 个选项）",
            isLocalizable: true
        )))
        guard isActiveInvocation(id) else { return }
        await events.publish(.sessionItem(SessionItem(
            id: "perm-\(request.id)",
            invocationID: id,
            kind: .permission,
            text: request.toolCallTitle,
            permissionID: request.id,
            sessionID: request.sessionID
        )))
        guard isActiveInvocation(id) else {
            await finalizeGhostPermission(request, invocationID: id)
            return
        }
        await events.publish(.permissionRequested(request))
        guard isActiveInvocation(id) else {
            await finalizeGhostPermission(request, invocationID: id)
            return
        }

        let broker = permissions
        let task = Task { [weak self] in
            let resolution = await broker.request(request)
            await self?.handlePermissionResolution(request, resolution)
        }
        active[id]?.permissionTasks[request.id] = task
    }

    /// 对被拒绝/丢弃的权限请求精确回复 Agent `cancelled`（会话已清理时无可回复对象）。
    private func rejectPermissionRequest(_ request: PermissionRequest, invocationID id: String) async {
        guard let session = active[id]?.session else { return }
        await session.respondToPermission(permissionID: request.id, resolution: .cancelled)
    }

    /// 处理权限代理返回的结果：移除待决记录，按需迁回 `prompting`，回复 Agent 并广播事件；
    /// 权限被取消时记录 `.permissionTimeout` 并触发调用取消。
    func handlePermissionResolution(_ request: PermissionRequest, _ resolution: PermissionResolution) async {
        let id = request.invocationID
        guard var inv = active[id],
              !inv.snapshot.state.isTerminal,
              !inv.finalizing,
              !inv.cancelling,
              inv.cancelReason == nil else { return }
        guard inv.pendingPermissionIDs.remove(request.id) != nil else { return }
        inv.pendingPermissionRequests.removeValue(forKey: request.id)
        inv.permissionTasks[request.id] = nil
        inv.lastActivityAt = ContinuousClock.now
        let session = inv.session

        // 仅信任属于本请求选项列表的非空 optionId；伪造/过期 id 按取消处理，
        // 并让会话回复、会话项与解析事件使用同一归一化结果。
        let effectiveResolution: PermissionResolution
        switch resolution {
        case .selected(let optionId):
            effectiveResolution = request.resolution(forOptionID: optionId) ?? .cancelled
        case .cancelled:
            effectiveResolution = .cancelled
        }
        let invalidOptionAnswered = if case .selected(let optionId) = resolution {
            request.resolution(forOptionID: optionId) == nil
        } else {
            false
        }
        let chosenReason: InvocationCancelReason = invalidOptionAnswered
            ? .invalidPermissionOption
            : .permissionTimeout
        switch effectiveResolution {
        case .selected(let optionId):
            // 只有最后一个 pending 权限被解决后才迁回 prompting；先迁移再回复 Agent，
            // 避免 Agent 立即返回时状态仍是 waitingForPermission。
            if inv.machine.state == .waitingForPermission, inv.pendingPermissionIDs.isEmpty {
                do {
                    try inv.machine.transition(to: .prompting)
                } catch {
                    active[id] = inv
                    await failInvocation(
                        invocationID: id,
                        error: GatewayError(code: .protocolError, message: "非法状态迁移：waitingForPermission → prompting")
                    )
                    return
                }
                inv.snapshot.synchronizeState(from: inv.machine)
                inv.snapshot.updatedAt = Date()
                active[id] = inv
                await events.publish(.invocationUpdated(inv.snapshot))
                // 发布等待期间可能已取消并完成收尾；不得再把 selected 回复给 Agent。
                guard isActiveInvocation(id) else {
                    await session?.respondToPermission(permissionID: request.id, resolution: .cancelled)
                    await publishPermissionSessionItem(request, resolution: .cancelled)
                    await events.publish(.permissionResolved(
                        permissionID: request.id,
                        invocationID: id,
                        resolution: .cancelled
                    ))
                    await publishTimeline(id, kind: .permission, text: "权限结果：cancelled（调用已取消）", isLocalizable: true)
                    return
                }
            } else {
                active[id] = inv
            }
            await session?.respondToPermission(permissionID: request.id, resolution: effectiveResolution)
            await publishPermissionSessionItem(request, resolution: effectiveResolution)
            await events.publish(.permissionResolved(permissionID: request.id, invocationID: id, resolution: effectiveResolution))
            await publishTimeline(id, kind: .permission, text: "权限结果：selected(\(optionId))", isLocalizable: false)

        case .cancelled:
            // 先记下取消原因（权限超时或选项无效），再回复 Agent；Agent 可能立即以 stopReason cancelled 返回。
            if inv.cancelReason == nil {
                inv.cancelReason = chosenReason
            }
            active[id] = inv
            await session?.respondToPermission(permissionID: request.id, resolution: effectiveResolution)
            await publishPermissionSessionItem(request, resolution: effectiveResolution)
            await events.publish(.permissionResolved(permissionID: request.id, invocationID: id, resolution: effectiveResolution))
            await publishTimeline(id, kind: .permission, text: "权限结果：cancelled", isLocalizable: true)
            if let current = active[id], !current.snapshot.state.isTerminal, current.cancelReason == chosenReason {
                await requestCancel(invocationID: id, reason: chosenReason)
            }
        }
    }

    /// 发布指定调用的 token 审计记录，并在超出上限时发布裁剪事件。
    func publishTokenAudit(invocationID id: String) async {
        if let record = await tokenVault.auditRecord(invocationID: id) {
            await events.publish(.tokenAudit(record))
        }
        let removed = await tokenVault.enforceAuditLimit(TokenVaultDefaults.auditLimit)
        if !removed.isEmpty {
            await events.publish(.tokenAuditsPruned(ids: removed))
        }
    }

    /// 发布权限会话条目（同 ID 覆盖更新为最终解析结果）。
    func publishPermissionSessionItem(_ request: PermissionRequest, resolution: PermissionResolution) async {
        await events.publish(.sessionItem(SessionItem(
            id: "perm-\(request.id)",
            invocationID: request.invocationID,
            kind: .permission,
            text: request.toolCallTitle,
            permissionID: request.id,
            permissionResolution: resolution,
            sessionID: request.sessionID
        )))
    }

    /// 取消流程清理掉尚未广播完的权限请求后，补发终态解析与已取消会话项，
    /// 保证即使 permissionRequested 与取消竞态也不会留下永久 pending 的权限卡。
    func finalizeGhostPermission(_ request: PermissionRequest, invocationID id: String) async {
        await publishPermissionSessionItem(request, resolution: .cancelled)
        await events.publish(.permissionResolved(
            permissionID: request.id,
            invocationID: id,
            resolution: .cancelled
        ))
    }

    /// 将某调用全部待决权限结束为 `cancelled`：先回复 Agent，再解除代理等待并发布解析事件。
    func cancelPendingPermissions(for id: String) async {
        guard let inv = active[id], !inv.pendingPermissionIDs.isEmpty else { return }
        let ids = inv.pendingPermissionIDs.sorted()
        let requests = inv.pendingPermissionRequests
        let session = inv.session
        active[id]?.pendingPermissionIDs.removeAll()
        active[id]?.pendingPermissionRequests.removeAll()
        for pid in ids {
            active[id]?.permissionTasks[pid]?.cancel()
            active[id]?.permissionTasks[pid] = nil
        }
        // 先精确回复 Agent 每个待处理权限为 cancelled，再清理 Broker 等待；避免 Agent 侧遗留未响应请求。
        for pid in ids {
            await session?.respondToPermission(permissionID: pid, resolution: .cancelled)
        }
        for pid in ids {
            // 精确按 permission id 取消：即便等待任务尚未注册到 Broker，也会记录为预解决结果。
            await permissions.resolve(permissionID: pid, resolution: .cancelled)
        }
        await permissions.cancel(invocationID: id)
        for pid in ids {
            let request = requests[pid] ?? PermissionRequest(
                id: pid,
                invocationID: id,
                toolCallTitle: "权限请求",
                options: []
            )
            await publishPermissionSessionItem(request, resolution: .cancelled)
            await events.publish(.permissionResolved(permissionID: pid, invocationID: id, resolution: .cancelled))
        }
        if !ids.isEmpty {
            await publishTimeline(id, kind: .permission, text: "权限结果：cancelled（调用结束）", isLocalizable: true)
        }
    }

    /// 仅取消属于指定子会话的待决权限：先回复 Agent `cancelled`，再解除代理等待并逐个发布解析事件。
    /// 不触碰根会话或其他子会话的待决权限，也不调用根权限代理的整调用取消。
    func cancelPendingPermissions(for id: String, sessionID: String) async {
        guard var inv = active[id] else { return }
        let ids = inv.pendingPermissionIDs
            .filter { inv.pendingPermissionRequests[$0]?.sessionID == sessionID }
            .sorted()
        guard !ids.isEmpty else { return }
        let requests = inv.pendingPermissionRequests
        let session = inv.session
        for pid in ids {
            inv.pendingPermissionIDs.remove(pid)
            inv.pendingPermissionRequests.removeValue(forKey: pid)
            inv.permissionTasks[pid]?.cancel()
            inv.permissionTasks[pid] = nil
        }
        // 仅当最后一个待决权限被取消后迁回 prompting，再回复 Agent，避免 Agent 立即返回时状态仍停等待权限。
        if inv.machine.state == .waitingForPermission, inv.pendingPermissionIDs.isEmpty {
            do {
                try inv.machine.transition(to: .prompting)
            } catch {
                active[id] = inv
                await failInvocation(
                    invocationID: id,
                    error: GatewayError(code: .protocolError, message: "非法状态迁移：waitingForPermission → prompting")
                )
                return
            }
            inv.snapshot.synchronizeState(from: inv.machine)
            inv.snapshot.updatedAt = Date()
            active[id] = inv
            await events.publish(.invocationUpdated(inv.snapshot))
        } else {
            active[id] = inv
        }
        for pid in ids {
            await session?.respondToPermission(permissionID: pid, resolution: .cancelled)
        }
        for pid in ids {
            await permissions.resolve(permissionID: pid, resolution: .cancelled)
        }
        for pid in ids {
            let request = requests[pid] ?? PermissionRequest(
                id: pid,
                invocationID: id,
                toolCallTitle: "权限请求",
                options: [],
                sessionID: sessionID
            )
            await publishPermissionSessionItem(request, resolution: .cancelled)
            await events.publish(.permissionResolved(permissionID: pid, invocationID: id, resolution: .cancelled))
        }
        await publishTimeline(id, kind: .permission, text: "权限结果：cancelled（子代理取消）", isLocalizable: true)
    }
}
