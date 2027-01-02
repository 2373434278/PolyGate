import Foundation
import PolyGateDomain

/// 调用创建请求（Chain 的 Execute 阶段组装）。
struct InvocationRequest: Sendable {
    let caller: CallerContext
    let target: AgentConfig
    let path: [String]
    let cwd: String
    let prompt: String
    let model: String?
    /// 调用方显式指定的审批模式；nil 表示沿用目标 Agent 的配置。
    let approvalMode: ApprovalMode?
    let ticket: ReservationTicket?
}

/// 取消原因分类，决定终态与错误码；首个原因一旦记录即固定。
enum InvocationCancelReason: Sendable, Equatable {
    case userCancelled
    case timeout
    case permissionTimeout
    /// 权限请求的选项 id 无效或已过期，按取消处理。
    case invalidPermissionOption
    case parentCancelled
    case shutdown
}

/// 会话流状态所属会话：根会话或某个子会话。
enum SessionStreamOwner: Hashable, Sendable {
    case root
    case child(String)
}

/// 会话流条目保留上限：长时间运行调用仅保留最近的工具明细与条目缓冲，避免无界内存增长。
enum InvocationStreamRetention {
    /// 每个会话所有者保留的工具调用明细数量上限。
    static let maxToolItems = 256
    /// 单次调用保留的会话条目缓冲数量上限。
    static let maxSessionBuffers = 256
}

/// 每个会话所有者独立的流式线程与工具合并状态。
struct SessionStreamState {
    var currentMessageItemID: String?
    var currentMessageThread: String?
    var currentThoughtItemID: String?
    var currentThoughtThread: String?
    var toolItems: [String: ToolCallDetail] = [:]
    /// 工具明细的插入顺序，用于超过上限时淘汰最旧条目。
    var toolItemOrder: [String] = []
}

/// 会话消息在协调器内的累积状态（元数据 + 有界内容缓冲）。
/// 内容以已拼接文本的形式保存在 `OutputBuffer` 中，保持与逐块 join("\n") 一致的显示文本，
/// 同时按输出上限截断，避免可追加 chunk 无界占用内存与复制成本。
struct SessionMessageState {
    var senderSessionID: String?
    var recipientSessionID: String?
    var senderMessageID: String?
    var recipientMessageID: String?
    var contentBuffer: OutputBuffer?
    var blockCount = 0

    var renderedText: String { contentBuffer?.text ?? "" }

    /// 整体替换内容：重置缓冲后写入新块。
    mutating func replaceContent(_ blocks: [SessionMessageBlock], limit: Int) {
        contentBuffer = OutputBuffer(limit: limit)
        blockCount = 0
        appendContent(blocks, limit: limit)
    }

    /// 追加内容块：块间以换行连接；截断后的追加不再改变文本。
    mutating func appendContent(_ blocks: [SessionMessageBlock], limit: Int) {
        guard !blocks.isEmpty else { return }
        if contentBuffer == nil {
            contentBuffer = OutputBuffer(limit: limit)
        }
        guard contentBuffer?.isTruncated != true else { return }
        for block in blocks {
            if blockCount > 0 {
                contentBuffer?.append("\n")
                if contentBuffer?.isTruncated == true { return }
            }
            contentBuffer?.append(block.text)
            blockCount += 1
            if contentBuffer?.isTruncated == true { return }
        }
    }
}

/// 单个活动调用的可变状态；所有字段仅在 `InvocationCoordinator` actor 内访问，通过整体写回 `active` 提交变更。
struct ActiveInvocation {
    let id: String
    let rootID: String
    let parentID: String?
    let target: AgentConfig
    let path: [String]
    let callerAgentID: String?
    /// 本次调用实际生效的审批模式（调用方覆盖优先，否则取目标 Agent 配置）。
    let approvalMode: ApprovalMode
    var machine: InvocationStateMachine
    var snapshot: InvocationSnapshot
    var output: OutputBuffer
    /// 调用方是否显式指定了模型（覆盖自动观察到的默认模型）。
    var modelExplicit = false
    /// 默认模型生命周期时间线是否已发布，保证每次调用最多发布一次。
    var defaultModelTimelinePublished = false
    /// 文本增量时间线是否已发布，避免每个流式分片都占用时间线容量。
    var textDeltaTimelinePublished = false
    var session: (any AgentSession)?
    var sessionID: String?
    var timeoutTask: Task<Void, Never>?
    var eventsTask: Task<Void, Never>?
    /// 最近一次可观察进展（会话事件、协议帧、权限处理或生命周期迁移）的时间；用于调用空闲超时重置。
    var lastActivityAt: ContinuousClock.Instant?
    var permissionTasks: [String: Task<Void, Never>] = [:]
    var pendingPermissionIDs: Set<String> = []
    var pendingPermissionRequests: [String: PermissionRequest] = [:]
    /// 首次取消原因；一旦写入不再被后续原因覆盖，并决定最终终态。
    var cancelReason: InvocationCancelReason?
    /// 取消流程已开始，用于防止重入并阻止后续状态迁移。
    var cancelling = false
    /// 正在写入终态，防止并发 finalize 与晚到事件覆盖终态。
    var finalizing = false
    // 会话流条目的增量缓冲（按调用隔离，复用 OutputBuffer 的计数缓存与截断逻辑）
    var sessionBuffers: [String: OutputBuffer] = [:]
    /// 会话条目缓冲的创建顺序，用于超过上限时淘汰最旧缓冲。
    var sessionBufferOrder: [String] = []
    /// 根会话与各子会话各自独立的当前消息/思考线程与工具合并状态。
    var streamStates: [SessionStreamOwner: SessionStreamState] = [:]
    /// 子代理会话记录（按 child sessionId 索引）。
    var subagents: [String: SubagentSessionRecord] = [:]
    /// 根/子会话的会话消息累积状态（owner → messageId → 状态）。
    var sessionMessages: [SessionStreamOwner: [String: SessionMessageState]] = [:]
    var observedInfo: AgentObservedInfo?
    /// 根会话最近一次上报的上下文用量；写入终态调用历史时使用。
    var contextUsage: ContextUsageSnapshot?

    /// 追加文本增量；先释放快照中共享的旧字符串，避免每次追加都整段复制。
    mutating func appendOutputText(_ delta: String) -> Bool {
        guard !output.isTruncated, !delta.isEmpty else { return false }
        snapshot.output = ""
        output.append(delta)
        snapshot.output = output.text
        return true
    }

    /// 确保指定会话条目的缓冲已创建；超过保留上限时淘汰最旧缓冲。
    mutating func ensureSessionBuffer(_ itemID: String, limit: Int) {
        guard sessionBuffers[itemID] == nil else { return }
        sessionBuffers[itemID] = OutputBuffer(limit: limit)
        sessionBufferOrder.append(itemID)
        guard sessionBufferOrder.count > InvocationStreamRetention.maxSessionBuffers else { return }
        let currentIDs = Set(streamStates.values.flatMap {
            [$0.currentMessageItemID, $0.currentThoughtItemID].compactMap { $0 }
        })
        if let index = sessionBufferOrder.firstIndex(where: { !currentIDs.contains($0) }) {
            let evicted = sessionBufferOrder.remove(at: index)
            sessionBuffers.removeValue(forKey: evicted)
        }
    }

    /// 追加会话条目片段并返回累积文本；已截断或空片段返回 `nil`。
    mutating func appendSessionPiece(_ itemID: String, _ piece: String) -> String? {
        guard sessionBuffers[itemID]?.append(piece) == true else { return nil }
        return sessionBuffers[itemID]?.text
    }

    /// 就地修改指定会话所有者的流状态；状态不存在时以空状态创建。
    mutating func mutateStreamState(_ owner: SessionStreamOwner, _ body: (inout SessionStreamState) -> Void) {
        var state = streamStates[owner] ?? SessionStreamState()
        body(&state)
        streamStates[owner] = state
    }
}

/// 关闭倒计数：跟踪尚未完成取消请求的根调用数量，供 `shutdown` 轮询等待。
actor ShutdownCountdown {
    private var remaining: Int

    /// 以需要等待的根调用数量初始化，计数不会低于 0。
    init(count: Int) {
        self.remaining = max(0, count)
    }

    /// 完成一个根调用，递减剩余计数。
    func finish() {
        remaining = max(0, remaining - 1)
    }

    /// 所有根调用是否都已进入收尾。
    var isFinished: Bool { remaining <= 0 }
}

/// 单调用的模型切换锁：保证同一调用的 `session/set_config_option` 发送顺序，等待者按 FIFO 唤醒。
/// actor 隔离使并发切换与取消清理无法竞争锁状态；被取消的等待者会移出队列并返回 `false`。
actor ModelSwitchLock {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var locked: Set<String> = []
    private var waiters: [String: [Waiter]] = [:]

    /// 获取某调用的锁；若已被占用则挂起，直到轮到自己。取消时返回 `false`。
    func acquire(_ invocationID: String) async -> Bool {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await self.acquireOrEnqueue(invocationID: invocationID, waiterID: waiterID)
        } onCancel: {
            Task { await self.cancelWaiter(invocationID: invocationID, waiterID: waiterID) }
        }
    }

    /// 原子获取或入队：同一 actor 隔离步骤内检查取消、抢占锁或注册等待者，避免与 `release` 交错丢唤醒。
    private func acquireOrEnqueue(invocationID: String, waiterID: UUID) async -> Bool {
        if Task.isCancelled { return false }
        if locked.insert(invocationID).inserted { return true }
        return await withCheckedContinuation { continuation in
            if Task.isCancelled {
                continuation.resume(returning: false)
                return
            }
            waiters[invocationID, default: []].append(
                Waiter(id: waiterID, continuation: continuation)
            )
        }
    }

    /// 移除被取消的等待者并唤醒为未获得锁；不改变当前持有者。
    private func cancelWaiter(invocationID: String, waiterID: UUID) {
        guard var pending = waiters[invocationID],
              let index = pending.firstIndex(where: { $0.id == waiterID }) else { return }
        let waiter = pending.remove(at: index)
        waiters[invocationID] = pending.isEmpty ? nil : pending
        waiter.continuation.resume(returning: false)
    }

    /// 释放某调用的锁；有等待者时按 FIFO 移交给下一个，否则清除锁标记。
    func release(_ invocationID: String) {
        guard var pending = waiters[invocationID], !pending.isEmpty else {
            locked.remove(invocationID)
            waiters[invocationID] = nil
            return
        }
        let next = pending.removeFirst()
        if pending.isEmpty {
            waiters[invocationID] = nil
        } else {
            waiters[invocationID] = pending
        }
        next.continuation.resume(returning: true)
    }
}
