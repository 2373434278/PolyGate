import Foundation
import PolyGateCore
import PolyGateDomain

extension AppModel {

    /// 事件入口。`.textDelta` 进入 20 Hz 合并；其它事件（状态、权限、时间线、清除、终态）立即刷新。
    func ingest(_ event: PipelineEvent) {
        if case .gatewayStatus(let status) = event.payload {
            applyGatewayStatus(status)
            return
        }
        if case .tokenAuditsPruned(let ids) = event.payload {
            let removed = Set(ids)
            prunedTokenAuditIDs.formUnion(removed)
            tokenAudits.removeAll { removed.contains($0.id) }
        }
        if case .cleared(let invocationIDs) = event.payload {
            countedTerminalIDs.subtract(invocationIDs)
        }
        store.apply(event)
        if case .invocationUpdated(let snapshot) = event.payload {
            noteTerminalSnapshot(snapshot)
        }
        // 高频事件（文本/会话条目/时间线/协议帧）统一按约 20Hz 合并同步，避免每个 chunk 触发全量 UI 刷新。
        switch event.payload {
        case .textDelta, .sessionItem, .timeline, .protocolFrame:
            scheduleTextFlush()
        default:
            syncFromStore()
        }
    }

    /// 首次见到某调用进入终态时将其耗时与成败计入 `agentStats`。
    private func noteTerminalSnapshot(_ snapshot: InvocationSnapshot) {
        guard snapshot.isTerminal, countedTerminalIDs.insert(snapshot.id).inserted else { return }
        var stats = agentStats[snapshot.targetAgentID] ?? AgentRunStats()
        stats.calls += 1
        if snapshot.state == .completed {
            stats.successes += 1
        } else {
            stats.failures += 1
            if let error = snapshot.error {
                stats.lastError = "\(error.code.rawValue): \(SensitiveText.singleLineRedacted(error.message))"
            } else if snapshot.state == .cancelled {
                stats.lastError = "CANCELLED"
            }
        }
        let finished = snapshot.finishedAt ?? snapshot.updatedAt
        stats.totalSeconds += max(0, finished.timeIntervalSince(snapshot.createdAt))
        agentStats[snapshot.targetAgentID] = stats
        scheduleHistoryRefresh()
    }

    /// 安排一次延迟文本合并刷新；已有待执行任务时不重复安排。
    private func scheduleTextFlush() {
        guard textFlushTask == nil else { return }
        let interval = textFlushInterval
        textFlushTask = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.textFlushTask = nil
            let changed = self.store.flushText()
            if !changed.isEmpty {
                self.textFlushCount += 1
            }
            self.syncFromStore()
        }
    }

    /// 按修订号把 `store` 的增量变化投影到可观察状态，并修正选中/聚焦与首次自动选中。
    private func syncFromStore() {
        let revisions = store.revisions
        if revisions.snapshots != syncedRevisions.snapshots {
            snapshots = store.snapshots
            rows = store.rows
            rowsRevision += 1
            clearFinishedEnabled = store.clearFinishedEnabled
        }
        if revisions.timelines != syncedRevisions.timelines { timelines = store.timelines }
        if revisions.permissions != syncedRevisions.permissions { pendingPermissions = store.pendingPermissions }
        if revisions.sessionItems != syncedRevisions.sessionItems { sessionItems = store.sessionItems }
        if revisions.subagents != syncedRevisions.subagents { subagents = store.subagents }
        if revisions.protocolFrames != syncedRevisions.protocolFrames { protocolFrames = store.protocolFrames }
        if revisions.contextUsage != syncedRevisions.contextUsage { contextUsage = store.contextUsage }
        if revisions.observedAgents != syncedRevisions.observedAgents { observedAgents = store.observedAgents }
        if revisions.tokenAudits != syncedRevisions.tokenAudits {
            var mergedAudits = Dictionary(uniqueKeysWithValues: tokenAudits.map { ($0.id, $0) })
            for record in store.sortedTokenAudits {
                if let existing = mergedAudits[record.id], existing.revokedAt != nil, record.revokedAt == nil {
                    continue
                }
                mergedAudits[record.id] = record
            }
            let newAudits = mergedAudits.values.sorted { lhs, rhs in
                if lhs.isActive != rhs.isActive { return lhs.isActive }
                return lhs.createdAt > rhs.createdAt
            }
            if tokenAudits != newAudits { tokenAudits = newAudits }
        }
        syncedRevisions = revisions

        if let pending = pendingSelectInvocationID, store.snapshots[pending] != nil {
            // 快照到达时若用户已改选其它调用或关闭检查器，不再抢占选中。
            if selectedInvocationID == nil || selectedInvocationID == pending {
                selectedInvocationID = pending
                inspectorOpen = true
                inspectorTab = .session
            }
            pendingSelectInvocationID = nil
        }
        if let selected = selectedInvocationID,
           store.snapshots[selected] == nil,
           selected != pendingSelectInvocationID {
            selectedInvocationID = nil
            inspectorOpen = false
        }
        if let focus = focusInvocationID, store.snapshots[focus] == nil {
            focusInvocationID = nil
        }
        if rows.isEmpty && store.snapshots.isEmpty {
            didAutoSelect = false
        }
        if !didAutoSelect, selectedInvocationID == nil, let first = rows.first {
            didAutoSelect = true
            selectedInvocationID = first.id
            inspectorOpen = true
        }
    }

    /// 应用来自 EventBus 的网关状态，并同步清理/设置横幅。
    private func applyGatewayStatus(_ status: GatewayStatus) {
        gatewayStatus = status
        switch status {
        case .running:
            gatewayFailureReason = nil
            portInUseMessage = nil
            errorBanner = nil
        case .stopped:
            gatewayFailureReason = nil
        case .failed(let message):
            gatewayFailureReason = message
        }
    }
}
