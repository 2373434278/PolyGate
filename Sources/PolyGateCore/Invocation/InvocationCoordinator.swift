import Foundation
import PolyGateDomain

/// 并发名额预占票据；`start` 消费票据，预检失败时由 `ConcurrencyGateHandler` 释放。
public struct ReservationTicket: Sendable, Hashable {
    /// 票据唯一标识，用于在 `reservations` 中定位预占名额。
    public let id: UUID

    /// 创建新的预占票据；默认生成新的 UUID，调用方通常无需自定义。
    public init(id: UUID = UUID()) {
        self.id = id
    }
}

/// 活动调用、调用树、状态机、超时、取消级联、权限等待、token 撤销与终态保留的中心（actor，Mediator）。
public actor InvocationCoordinator {
    let limits: GatewayLimits
    let registry: any AgentRegistry
    let sessionFactory: any AgentSessionFactory
    let tokenVault: any TokenVaulting
    let events: any EventPublishing
    let permissions: any PermissionResolving
    let endpoint: any MCPEndpointLocating
    /// 终态调用历史写入端口；写入失败只记录日志，不改变调用结果。
    let history: any CallHistoryRecording

    var active: [String: ActiveInvocation] = [:]
    private var reservations: Set<UUID> = []
    /// 运行时切换/更新安装闸门嵌套计数；大于 0 时阻止新的并发名额预占/启动，避免旧运行时被替换后仍有调用写入。
    private var runtimeSwitchDepth = 0
    /// 等待活动调用排空期间的准入暂停嵌套计数；大于 0 时阻止新的预占、探测与启动。
    private var mutationDeferralDepth = 0
    var retained: [String: InvocationSnapshot] = [:]
    var retainedRootOrder: [String] = []
    var results: [String: Result<AgentCallResult, GatewayError>] = [:]
    var waiters: [String: [CheckedContinuation<Result<AgentCallResult, GatewayError>, Never>]] = [:]
    var cleanupTasks: [String: Task<Void, Never>] = [:]
    var sessionsClosing: [String: any AgentSession] = [:]
    /// 正在创建或探测中的会话 id；排除在独占变更许可之外。
    private var probesInFlight: Set<String> = []
    /// `shutdown(timeout:)` 开始后置为 true 且不再复位：晚到的探测会话会被立即强制结束。
    private var shutdownInProgress = false
    var observedByAgent: [String: AgentObservedInfo] = [:]

    /// 每次模型切换的单调序号；用于丢弃被后续选择取代的旧切换。
    var modelSwitchSequence: [String: Int] = [:]
    /// 每次调用串行化模型切换的锁。
    let modelSwitchLock = ModelSwitchLock()

    /// 创建协调器并注入全部依赖；构造本身不进行 I/O，状态为空。
    /// - Parameters:
    ///   - limits: 并发上限、输出截断、超时与终态保留上限等运行时限制。
    ///   - registry: 按 ID 查询 Agent 配置，用于探测与调用方名称解析。
    ///   - sessionFactory: 为目标 Agent 创建子进程会话。
    ///   - tokenVault: 铸造/撤销/审计短期 MCP token。
    ///   - events: 事件发布器，所有快照、时间线、会话条目均经此输出。
    ///   - permissions: 权限请求代理，将待决权限转交调用方并等待结果。
    ///   - endpoint: 网关 MCP 端点，用于向支持 HTTP MCP 的 Agent 注入 server 配置。
    ///   - history: 终态调用历史写入端口；写入失败仅记录日志，不改变调用结果。
    public init(
        limits: GatewayLimits,
        registry: any AgentRegistry,
        sessionFactory: any AgentSessionFactory,
        tokenVault: any TokenVaulting,
        events: any EventPublishing,
        permissions: any PermissionResolving,
        endpoint: any MCPEndpointLocating,
        history: any CallHistoryRecording
    ) {
        self.limits = limits
        self.registry = registry
        self.sessionFactory = sessionFactory
        self.tokenVault = tokenVault
        self.events = events
        self.permissions = permissions
        self.endpoint = endpoint
        self.history = history
    }

    // MARK: - 并发名额

    /// 标记运行时切换或更新安装闸门开始并阻止新的并发名额预占/启动；支持嵌套计数，返回当前已占用的名额数量。
    public func beginRuntimeSwitch() -> (active: Int, reserved: Int) {
        runtimeSwitchDepth += 1
        return (active.count, reservations.count)
    }

    /// 结束一次运行时切换或更新安装闸门限制；必须与一次 `beginRuntimeSwitch` 配对，
    /// 全部计数结束后才恢复调用准入。
    public func endRuntimeSwitch() {
        precondition(runtimeSwitchDepth > 0, "endRuntimeSwitch 调用次数多于 beginRuntimeSwitch")
        runtimeSwitchDepth -= 1
    }

    /// 原子获取短时独占变更许可：仅当无活动/预占调用且无其他切换闸门时成功，并在释放前阻止新调用准入。
    /// - Returns: 是否成功获取许可。
    public func beginExclusiveMutation() -> Bool {
        guard runtimeSwitchDepth == 0,
              active.isEmpty,
              reservations.isEmpty,
              probesInFlight.isEmpty,
              sessionsClosing.isEmpty else {
            return false
        }
        runtimeSwitchDepth = 1
        return true
    }

    /// 结束 `beginExclusiveMutation` 获取的独占变更许可；必须与一次成功获取配对。
    public func endExclusiveMutation() {
        precondition(runtimeSwitchDepth > 0, "endExclusiveMutation 调用次数多于 beginExclusiveMutation")
        runtimeSwitchDepth -= 1
    }

    /// 登记等待活动调用排空期间的调用准入暂停；阻止新的预占、探测与启动，支持嵌套计数。
    /// `reserveSlot` 同时检查 `runtimeSwitchDepth` 与 `mutationDeferralDepth`，因此排空等待期间
    /// 新调用一律立即得到 `BUSY`，不会在排空过程中重新增长活动调用数。
    public func beginExclusiveMutationDeferral() {
        mutationDeferralDepth += 1
    }

    /// 结束等待活动调用排空期间的调用准入暂停；必须与一次 `beginExclusiveMutationDeferral` 配对。
    public func endExclusiveMutationDeferral() {
        precondition(
            mutationDeferralDepth > 0,
            "endExclusiveMutationDeferral 调用次数多于 beginExclusiveMutationDeferral"
        )
        mutationDeferralDepth -= 1
    }

    /// 原子预占一个并发名额；运行时切换/等待排空期间或全局活动调用 + 预占已达上限时立即抛 `BUSY`，不排队。
    public func reserveSlot() throws -> ReservationTicket {
        if runtimeSwitchDepth > 0 || mutationDeferralDepth > 0 {
            throw GatewayError(code: .busy, message: "运行时正在切换，请稍后重试")
        }
        try ConcurrencyPolicy.validate(
            active: active.count,
            reserved: reservations.count,
            maxConcurrent: limits.maxConcurrent
        )
        let ticket = ReservationTicket()
        reservations.insert(ticket.id)
        return ticket
    }

    /// 释放尚未被 `start` 消费的预占；已消费或未知票据是安全的空操作。
    public func releaseReservation(_ ticket: ReservationTicket) {
        reservations.remove(ticket.id)
    }

    // MARK: - 查询

    /// 当前仍处于 `active` 的调用数量（包含正在取消/收尾中的调用）。
    public func activeInvocationCount() -> Int { active.count }

    /// 已被 `reserveSlot` 预占但尚未被 `start` 消费的名额数量。
    public func reservedSlotCount() -> Int { reservations.count }

    /// 并发名额使用情况：`active` 为活动调用数，`reserved` 为待消费预占数，`admissionBlocked` 表示运行时切换/排空闸门是否阻止新准入。
    public func concurrencyUsage() -> (active: Int, reserved: Int, admissionBlocked: Bool) {
        (active.count, reservations.count, runtimeSwitchDepth > 0 || mutationDeferralDepth > 0)
    }

    /// 独占变更许可的完整阻塞状态（活动/预占/探测/收尾会话与切换闸门深度）。
    public func exclusiveMutationUsage() -> ExclusiveMutationUsage {
        ExclusiveMutationUsage(
            active: active.count,
            reserved: reservations.count,
            probesInFlight: probesInFlight.count,
            sessionsClosing: sessionsClosing.count,
            runtimeSwitchDepth: runtimeSwitchDepth
        )
    }

    /// 按 ID 查询调用快照：优先返回活动调用，其次返回保留的终态快照；不存在返回 `nil`。
    public func snapshot(invocationID: String) -> InvocationSnapshot? {
        active[invocationID]?.snapshot ?? retained[invocationID]
    }

    /// 返回所有活动与保留终态的调用快照（同一 ID 只返回一次，顺序不保证）。
    public func allSnapshots() -> [InvocationSnapshot] {
        var snapshots = retained
        for (id, invocation) in active {
            snapshots[id] = invocation.snapshot
        }
        return Array(snapshots.values)
    }

    /// 返回当前活动调用的 ID，按字典序排序。
    public func activeIDs() -> [String] {
        active.keys.sorted()
    }

    /// 调用是否仍可接受交互：未进入终态、未在取消或收尾中。
    public func isActiveInvocation(_ id: String) -> Bool {
        guard let inv = active[id] else { return false }
        return !inv.cancelling && !inv.finalizing && inv.cancelReason == nil && !inv.snapshot.state.isTerminal
    }

    /// 仍保留终态快照的调用 ID 集合。
    public func retainedInvocationIDs() -> Set<String> {
        Set(retained.keys)
    }

    /// 保留各 Agent 最近一次观察信息（调用终态后仍可查询，供模型选择与列表展示）。
    public func observedInfo(agentID: String) -> AgentObservedInfo? {
        observedByAgent[agentID]
    }

    /// 探测目标 Agent 的会话能力与可选模型（initialize + session/new，不发送 prompt）。
    /// 探测结果合并进观察缓存并发布 `.agentObserved`，与真实调用共享同一份观察状态。
    public func probeAgentObservation(
        agentID: String,
        cwd: String,
        timeout: Duration = .seconds(15)
    ) async -> Result<AgentObservedInfo, GatewayError> {
        guard let target = await registry.find(id: agentID) else {
            return .failure(GatewayError(code: .agentNotFound, message: "未找到 Agent：\(agentID)"))
        }
        guard target.enabled else {
            return .failure(GatewayError(code: .agentDisabled, message: "Agent 已停用：\(target.name)"))
        }
        let resolvedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        let probeCwd = resolvedCwd.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.path : resolvedCwd
        let probeID = "probe-\(UUID().uuidString.lowercased())"
        guard runtimeSwitchDepth == 0, mutationDeferralDepth == 0 else {
            return .failure(GatewayError(code: .busy, message: "运行时正在切换，请稍后重试"))
        }
        guard !shutdownInProgress else {
            return .failure(GatewayError(code: .cancelled, message: "应用正在退出，探测已取消"))
        }
        probesInFlight.insert(probeID)
        defer { probesInFlight.remove(probeID) }
        let session: any AgentSession
        do {
            session = try await sessionFactory.makeSession(
                config: target,
                cwd: probeCwd,
                invocationID: probeID
            )
        } catch {
            return .failure(InvocationFormatting.probeError(error))
        }
        // 从创建起即纳入关闭跟踪：探测进行中或成功后的后台 shutdown 都受 shutdown(timeout:) 管理。
        sessionsClosing[probeID] = session
        if shutdownInProgress {
            // 创建期间已开始退出：晚到的会话不能逃逸，立即强制结束并返回取消。
            await session.forceKill()
            cleanupDidFinish(invocationID: probeID)
            return .failure(GatewayError(code: .cancelled, message: "应用正在退出，探测已取消"))
        }
        guard let probing = session as? any AgentObservationProbing else {
            await session.forceKill()
            cleanupDidFinish(invocationID: probeID)
            if let existing = observedByAgent[agentID] {
                return .success(existing)
            }
            return .failure(GatewayError(code: .agentError, message: "探测模型失败：该 Agent 会话不支持模型探测"))
        }
        let outcome = await AgentObservationProbeRunner.run(
            session: session,
            probing: probing,
            timeout: timeout,
            mapError: { InvocationFormatting.probeError($0) }
        )
        switch outcome {
        case .success(let info):
            let merged = (observedByAgent[agentID] ?? AgentObservedInfo()).merging(info)
            observedByAgent[agentID] = merged
            await events.publish(.agentObserved(agentID: agentID, info: merged))
            // 收尾放在后台，避免已拿到模型列表的 UI 等待进程退出；登记清理以使 shutdown 可等待/强制终止。
            scheduleCleanup(invocationID: probeID, session: session, eventsTask: nil)
            return .success(merged)
        case .failure(let error):
            await session.forceKill()
            cleanupDidFinish(invocationID: probeID)
            return .failure(error)
        }
    }

    // MARK: - 启动与等待

    /// 消费预占票据、创建调用记录并异步执行（starting → initializing → creatingSession → prompting → 终态）。
    @discardableResult
    func start(_ request: InvocationRequest) async throws -> String {
        guard let ticket = request.ticket else {
            throw GatewayError(code: .busy, message: "缺少并发预留票据，请先调用 reserveSlot")
        }
        guard reservations.remove(ticket.id) != nil else {
            throw GatewayError(code: .busy, message: "并发预留票据无效或已被消费")
        }
        if runtimeSwitchDepth > 0 || mutationDeferralDepth > 0 {
            throw GatewayError(code: .busy, message: "运行时正在切换，请稍后重试")
        }
        let id = UUID().uuidString.lowercased()
        let parent = request.caller.parentInvocationID.flatMap { parentID -> ActiveInvocation? in
            guard let inv = active[parentID],
                  !inv.cancelling,
                  !inv.finalizing,
                  inv.cancelReason == nil,
                  !inv.snapshot.state.isTerminal else { return nil }
            return inv
        }
        // 父调用不在 active（已终态/已清除/竞态）时不要产生 parentID 指向旧调用的孤儿快照。
        let effectiveParentID = parent?.id
        let rootID = parent?.rootID ?? id

        let snapshot = InvocationSnapshot(
            id: id,
            rootID: rootID,
            parentID: effectiveParentID,
            callerAgentID: request.caller.callingAgentID,
            targetAgentID: request.target.id,
            path: request.path,
            cwd: request.cwd,
            prompt: request.prompt,
            model: request.model,
            modelExplicit: request.model != nil,
            state: .starting
        )
        var invocation = ActiveInvocation(
            id: id,
            rootID: rootID,
            parentID: effectiveParentID,
            target: request.target,
            path: request.path,
            callerAgentID: request.caller.callingAgentID,
            approvalMode: request.approvalMode ?? request.target.approvalMode,
            machine: InvocationStateMachine(),
            snapshot: snapshot,
            output: OutputBuffer(limit: limits.maxOutputCharacters)
        )
        invocation.modelExplicit = request.model != nil
        active[id] = invocation

        let callerName = request.caller.source.isExternal
            ? "你的 Agent"
            : (request.caller.callingAgentID ?? "Agent")
        let pathText = "[\(request.path.joined(separator: ", "))]"

        // 先发布 starting 快照，再发布其它事件：避免在后续 await 挂起期间被并发取消后，
        // 旧的 starting 快照覆盖已经发布的终态。
        await events.publish(.invocationUpdated(snapshot))

        if let parentID = effectiveParentID {
            let entry = TimelineEntry(
                invocationID: parentID,
                kind: .childCall,
                text: "子调用 → \(request.target.name)（path \(pathText)，调用 ID \(id)）",
                isLocalizable: false
            )
            await events.publish(.timeline(entry))
        }

        await events.publish(.timeline(TimelineEntry(
            invocationID: id,
            kind: .lifecycle,
            text: "调用创建：\(callerName) → \(request.target.name)（path \(pathText)）",
            isLocalizable: false
        )))
        await events.publish(.sessionItem(SessionItem(
            id: "prompt-\(id)",
            invocationID: id,
            kind: .userPrompt,
            text: request.prompt
        )))

        Task { [weak self] in
            await self?.runInvocation(invocationID: id)
        }
        return id
    }

    /// 等待调用结束；成功返回最终结果，失败/取消抛出 `GatewayError`。
    public func waitForResult(invocationID: String) async throws -> AgentCallResult {
        if let finished = results[invocationID] {
            return try finished.get()
        }
        // 终态结果已被 clearFinished/淘汰移除，但快照仍保留：直接合成结果，避免永久挂起。
        if active[invocationID] == nil {
            if let snapshot = retained[invocationID] {
                if snapshot.state == .completed {
                    return AgentCallResult(
                        invocationID: snapshot.id,
                        text: snapshot.output,
                        stopReason: snapshot.stopReason ?? "end_turn"
                    )
                }
                throw snapshot.error ?? GatewayError(code: .cancelled, message: "调用已结束")
            }
            throw GatewayError(code: .cancelled, message: "调用已被清除")
        }
        let result: Result<AgentCallResult, GatewayError> = await withCheckedContinuation { continuation in
            if let finished = self.results[invocationID] {
                continuation.resume(returning: finished)
            } else if self.active[invocationID] == nil {
                continuation.resume(returning: .failure(GatewayError(code: .cancelled, message: "调用已被清除")))
            } else {
                self.waiters[invocationID, default: []].append(continuation)
            }
        }
        return try result.get()
    }

    // MARK: - 取消

    /// UI 取消或 MCP 客户端任务取消：级联取消活动后代后取消自身。
    public func cancel(invocationID: String) async {
        await requestCancel(invocationID: invocationID, reason: .userCancelled)
    }

    /// 取消已声明支持取消的子代理会话：先结束该子会话的待决权限，再发送 `session/cancel`。
    /// 不修改根调用的取消/终态状态，不结束根事件流；调用已终态、正在取消/收尾或记录不支持取消时为空操作。
    public func cancelSubagent(invocationID: String, sessionID: String) async {
        guard let inv = active[invocationID],
              !inv.snapshot.state.isTerminal,
              !inv.finalizing,
              !inv.cancelling,
              inv.cancelReason == nil,
              let record = inv.subagents[sessionID],
              record.capabilities?.canCancel == true else { return }
        await cancelPendingPermissions(for: invocationID, sessionID: sessionID)
        guard let current = active[invocationID],
              !current.snapshot.state.isTerminal,
              !current.finalizing,
              !current.cancelling,
              current.cancelReason == nil,
              let session = current.session else { return }
        await session.cancelSubagent(sessionID: sessionID)
    }

    /// 清除没有任何活动后代的终态根树；返回被删除的全部调用 id（根 + 后代）并发布 `.cleared`。
    @discardableResult
    public func clearFinished() async -> Set<String> {
        let activeRoots = Set(active.keys.map { effectiveRootID(for: $0) })
        var effectiveRoots: [String: String] = [:]
        effectiveRoots.reserveCapacity(retained.count)
        for id in retained.keys {
            effectiveRoots[id] = effectiveRootID(for: id)
        }
        let terminalRoots = retained.values.filter { snapshot in
            effectiveRoots[snapshot.id] == snapshot.id
                && snapshot.isTerminal
                && !activeRoots.contains(snapshot.rootID)
        }.map(\.id)
        guard !terminalRoots.isEmpty else { return [] }
        let rootSet = Set(terminalRoots)
        let removed = Set(retained.keys.filter { rootSet.contains(effectiveRoots[$0] ?? $0) })
        guard !removed.isEmpty else { return [] }
        for id in removed {
            retained.removeValue(forKey: id)
            results.removeValue(forKey: id)
        }
        retainedRootOrder.removeAll { rootSet.contains($0) || retained[$0] == nil }
        await events.publish(.cleared(invocationIDs: removed.sorted()))
        return removed
    }

    /// 在活动区与保留区沿 `parentID` 上溯得到有效根。
    /// 父快照缺失或父调用不在内存中时，把当前调用视为有效根；用于对齐 UI 的根行判定与终态清理/淘汰。
    func effectiveRootID(for id: String) -> String {
        var current = id
        var visited = Set<String>()
        while visited.insert(current).inserted {
            let parentID: String?
            if let snapshot = retained[current] {
                parentID = snapshot.parentID
            } else if let invocation = active[current] {
                parentID = invocation.snapshot.parentID
            } else {
                return current
            }
            guard let parentID,
                  retained[parentID] != nil || active[parentID] != nil else {
                return current
            }
            current = parentID
        }
        return current
    }

    /// App 退出：并行取消全部活动调用，最多等待 `timeout`，之后强制结束剩余子进程与探测会话。
    public func shutdown(timeout: Duration = .seconds(GatewayTeardown.appShutdownSeconds)) async {
        shutdownInProgress = true
        defer { shutdownInProgress = false }
        let topIDs = active.values.filter { invocation in
            guard let parentID = invocation.parentID else { return true }
            guard let parent = active[parentID] else { return true }
            // 父调用已在取消/收尾时不会再级联子调用，必须把子调用本身当作关闭根。
            return parent.snapshot.state.isTerminal || parent.finalizing || parent.cancelling
        }.map(\.id).sorted()

        let countdown = ShutdownCountdown(count: topIDs.count)
        for id in topIDs {
            Task { [weak self] in
                await self?.requestCancel(invocationID: id, reason: .shutdown)
                await countdown.finish()
            }
        }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while await !countdown.isFinished && ContinuousClock.now < deadline {
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                break
            }
        }
        while (!cleanupTasks.isEmpty || !probesInFlight.isEmpty) && ContinuousClock.now < deadline {
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                break
            }
        }

        let remaining = sessionsClosing.values
        for session in remaining {
            await session.forceKill()
        }
        // 超时后仍停留在 active 的调用（例如卡在 session/cancel 或权限代理等待）也必须强制结束子进程。
        let activeSessions = active.values.compactMap(\.session)
        for session in activeSessions {
            await session.forceKill()
        }
        // 给清理任务一点时间收尾，不再无限等待。
        if !cleanupTasks.isEmpty {
            try? await Task.sleep(for: .milliseconds(80))
        }
    }

}
