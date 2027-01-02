import Foundation
import PolyGateDomain

extension InvocationCoordinator {
    /// 将 Agent 上报的默认模型写入尚未显式指定模型的调用快照，并仅发布一次默认模型时间线。
    func applyDefaultObservedModel(_ model: String, invocationID id: String) async {
        guard var inv = active[id], isActiveInvocation(id), !inv.modelExplicit else { return }
        var changed = false
        if inv.snapshot.model != model {
            inv.snapshot.model = model
            inv.snapshot.updatedAt = Date()
            changed = true
        }
        let shouldPublishTimeline = !inv.defaultModelTimelinePublished
        if shouldPublishTimeline {
            inv.defaultModelTimelinePublished = true
        }
        if changed || shouldPublishTimeline {
            active[id] = inv
        }
        if changed {
            await events.publish(.invocationUpdated(inv.snapshot))
            guard isActiveInvocation(id) else { return }
        }
        if shouldPublishTimeline {
            await publishTimeline(id, kind: .lifecycle, text: "session/new：Agent 默认模型 model = \(model)", isLocalizable: true)
        }
    }

    /// 主动切换某次活动调用的模型；仅本次调用生效（ACP `session/set_config_option`）。
    /// 同一调用的切换按到达顺序串行执行；尚未发送即被后续选择取代或取消的旧请求不会发送；
    /// 已实际发送成功的切换即使随后被取代或取消也会按真实生效模型写回快照与时间线。
    public func switchModel(invocationID: String, modelID: String) async throws -> InvocationSnapshot {
        let target = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            throw GatewayError(code: .invalidArgument, message: "模型 id 不能为空")
        }
        guard let inv = active[invocationID], isActiveInvocation(invocationID) else {
            throw GatewayError(code: .invalidArgument, message: "调用已结束，模型不可再切换")
        }
        guard let sessionID = inv.sessionID, let session = inv.session else {
            throw GatewayError(code: .modelUnavailable, message: "会话尚未创建，暂不可切换模型")
        }
        if target == inv.snapshot.model {
            // 显式选择与当前（可能是自动观测得到的）默认模型相同，也必须记录显式决定，防止后续观测覆盖。
            guard !inv.modelExplicit else { return inv.snapshot }
            var updated = inv
            updated.modelExplicit = true
            updated.snapshot.modelExplicit = true
            updated.snapshot.updatedAt = Date()
            active[invocationID] = updated
            await events.publish(.invocationUpdated(updated.snapshot))
            return updated.snapshot
        }
        guard let configurable = session as? any ModelConfigurableSession else {
            throw GatewayError(code: .modelUnavailable, message: "目标 Agent 不支持切换模型：\(target)")
        }

        let sequence = (modelSwitchSequence[invocationID] ?? 0) + 1
        modelSwitchSequence[invocationID] = sequence
        let oldModel = inv.snapshot.model
        let callerName: String
        if let callerID = inv.callerAgentID,
           let caller = await registry.find(id: callerID) {
            callerName = caller.name
        } else {
            callerName = "外部调用方"
        }

        guard await acquireModelSwitchLock(invocationID) else {
            throw GatewayError(code: .cancelled, message: "调用已取消")
        }
        let result: Result<InvocationSnapshot, GatewayError>
        do {
            result = .success(try await performModelSwitch(
                invocationID: invocationID,
                target: target,
                sequence: sequence,
                sessionID: sessionID,
                configurable: configurable,
                oldModel: oldModel,
                callerName: callerName
            ))
        } catch let error as GatewayError {
            result = .failure(error)
        } catch {
            result = .failure(GatewayError(code: .modelUnavailable, message: "切换模型失败：\(target)"))
        }
        await releaseModelSwitchLock(invocationID)
        return try result.get()
    }

    /// 在持有模型切换锁时执行一次切换并写回快照。
    private func performModelSwitch(
        invocationID: String,
        target: String,
        sequence: Int,
        sessionID: String,
        configurable: any ModelConfigurableSession,
        oldModel: String?,
        callerName: String
    ) async throws -> InvocationSnapshot {
        if Task.isCancelled {
            throw GatewayError(code: .cancelled, message: "模型切换已取消")
        }
        guard modelSwitchSequence[invocationID] == sequence,
              let locked = active[invocationID],
              isActiveInvocation(invocationID) else {
            // 仅当请求被更晚的选择取代且调用仍可交互时返回当前快照；取消/收尾场景必须明确失败。
            if let current = active[invocationID],
               isActiveInvocation(invocationID),
               modelSwitchSequence[invocationID] != sequence {
                return current.snapshot
            }
            if let current = active[invocationID],
               current.cancelling || current.cancelReason != nil {
                throw GatewayError(code: .cancelled, message: "模型切换已取消")
            }
            throw GatewayError(code: .invalidArgument, message: "调用已结束，模型不可再切换")
        }
        if locked.snapshot.model == target {
            return locked.snapshot
        }
        let effectiveOldModel = locked.snapshot.model ?? oldModel
        do {
            try await configurable.setSessionModel(sessionID: sessionID, modelID: target)
        } catch let error as GatewayError {
            throw error
        } catch {
            throw GatewayError(code: .modelUnavailable, message: "切换模型失败：\(target)")
        }

        // 会话模型已实际变更：只要调用尚未写入终态（或已进入收尾但快照仍在保留区），
        // 即使请求已被后续选择取代或已取消，也必须写回真实模型并标记显式指定，避免快照与会话不一致。
        let updated: InvocationSnapshot
        if var after = active[invocationID],
           !after.snapshot.state.isTerminal,
           !after.finalizing {
            after.modelExplicit = true
            after.snapshot.model = target
            after.snapshot.modelExplicit = true
            after.snapshot.updatedAt = Date()
            active[invocationID] = after
            updated = after.snapshot
        } else if var retainedSnapshot = retained[invocationID] {
            // finalize 已接管会话并保留终态快照：同步保留区，避免终态视图仍显示切换前的模型。
            retainedSnapshot.model = target
            retainedSnapshot.modelExplicit = true
            retainedSnapshot.updatedAt = Date()
            retained[invocationID] = retainedSnapshot
            updated = retainedSnapshot
        } else {
            throw GatewayError(code: .invalidArgument, message: "调用已结束，模型不可再切换")
        }
        await events.publish(.invocationUpdated(updated))
        // 快照已生效，时间线无条件记录本次实际发送成功的切换，不受之后取代请求影响。
        await events.publish(.timeline(TimelineEntry(
            invocationID: invocationID,
            kind: .model,
            text: "调用方「\(callerName)」切换模型：\(effectiveOldModel ?? "未上报") → \(target)（session/set_config_option · 仅本次调用生效）",
            isLocalizable: true
        )))
        return updated
    }

    /// 获取某调用的模型切换锁；若已有切换在执行或等待者被取消则返回 `false`。
    private func acquireModelSwitchLock(_ invocationID: String) async -> Bool {
        await modelSwitchLock.acquire(invocationID)
    }

    /// 释放某调用的模型切换锁；有等待者时按 FIFO 移交给下一个，否则清除锁标记。
    private func releaseModelSwitchLock(_ invocationID: String) async {
        await modelSwitchLock.release(invocationID)
    }
}
