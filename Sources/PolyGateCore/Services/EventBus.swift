import Foundation
import PolyGateDomain

/// 订阅句柄：先处理 `snapshot`，再接 `stream`，两者无缝衔接、不丢事件。
public struct EventSubscription: Sendable {
    /// 订阅建立时 EventBus 中保留的历史事件（可能因 `historyLimit` 上限而只含最近若干条）。
    public let snapshot: [PipelineEvent]
    /// 订阅之后发布的实时事件（单调 sequence 递增，自 snapshot 之后开始）。
    public let stream: AsyncStream<PipelineEvent>

    /// 创建订阅句柄；通常由 `EventBus.subscribe()` 返回。
    public init(snapshot: [PipelineEvent], stream: AsyncStream<PipelineEvent>) {
        self.snapshot = snapshot
        self.stream = stream
    }
}

/// 事件总线（actor，Observer）。发布带单调递增 sequence 的 `PipelineEvent`，保存最近 `historyLimit` 条。
public actor EventBus: EventPublishing, EventSubscribing {
    private var history: [PipelineEvent] = []
    private var nextSequence: Int = 1
    private var subscribers: [UUID: AsyncStream<PipelineEvent>.Continuation] = [:]
    private let historyLimit: Int

    /// 创建事件总线。
    /// - Parameter historyLimit: 历史环形缓冲保留的最大事件数；小于 1 时按 1 处理。
    public init(historyLimit: Int = 500) {
        self.historyLimit = max(1, historyLimit)
    }

    /// 发布事件：分配单调递增的 sequence、追加到历史（超出上限时淘汰最旧事件），并广播给所有订阅者。
    /// - Parameter payload: 要包装并广播的事件负载。
    public func publish(_ payload: PipelineEventPayload) async {
        let event = PipelineEvent(sequence: nextSequence, payload: payload)
        nextSequence += 1
        history.append(event)
        if history.count > historyLimit {
            history.removeFirst(history.count - historyLimit)
        }
        for continuation in subscribers.values {
            continuation.yield(event)
        }
    }

    /// 当前保留的历史与下一 sequence。
    public func snapshot() -> (events: [PipelineEvent], nextSequence: Int) {
        (history, nextSequence)
    }

    /// 原子地取快照并注册实时流，避免快照与实时流之间漏事件。
    public func subscribe() -> EventSubscription {
        let id = UUID()
        let (stream, continuation) = AsyncStream<PipelineEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(historyLimit)
        )
        subscribers[id] = continuation
        let snapshot = history
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return EventSubscription(snapshot: snapshot, stream: stream)
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    deinit {
        for continuation in subscribers.values {
            continuation.finish()
        }
    }
}
