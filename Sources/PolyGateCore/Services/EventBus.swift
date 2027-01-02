import Foundation
import PolyGateDomain

/// 订阅生命周期：订阅句柄与实时流共同持有；全部释放后结束底层流并触发 `onTermination` 清理登记。
private final class SubscriptionLifetime: Sendable {
    /// 底层事件流 continuation。
    private let continuation: AsyncStream<PipelineEvent>.Continuation

    /// 创建生命周期持有者。
    /// - Parameter continuation: 订阅对应的流 continuation。
    init(continuation: AsyncStream<PipelineEvent>.Continuation) {
        self.continuation = continuation
    }

    deinit {
        continuation.finish()
    }
}

/// 订阅实时事件流：保留订阅生命周期，只要订阅句柄或该流任一存活，底层流不会被提前结束。
public struct EventStream: AsyncSequence, Sendable {
    /// 流中的事件元素。
    public typealias Element = PipelineEvent
    /// 底层事件流。
    private let base: AsyncStream<PipelineEvent>
    /// 订阅生命周期；为 nil 时由外部提供的流自行管理生命周期。
    private let lifetime: SubscriptionLifetime?

    /// 以内部生命周期创建实时流。
    /// - Parameters:
    ///   - base: 底层事件流。
    ///   - lifetime: 订阅生命周期持有者。
    fileprivate init(base: AsyncStream<PipelineEvent>, lifetime: SubscriptionLifetime?) {
        self.base = base
        self.lifetime = lifetime
    }

    /// 以已有事件流创建实时流（不额外管理生命周期）。
    /// - Parameter base: 底层事件流。
    public init(_ base: AsyncStream<PipelineEvent>) {
        self.base = base
        self.lifetime = nil
    }

    /// 实时流的异步迭代器；同时持有订阅生命周期，避免流或订阅句柄先释放导致迭代被提前结束。
    public struct AsyncIterator: AsyncIteratorProtocol {
        /// 底层流迭代器。
        private var base: AsyncStream<PipelineEvent>.AsyncIterator
        /// 订阅生命周期。
        private let lifetime: SubscriptionLifetime?

        /// 创建迭代器。
        fileprivate init(base: AsyncStream<PipelineEvent>.AsyncIterator, lifetime: SubscriptionLifetime?) {
            self.base = base
            self.lifetime = lifetime
        }

        /// 读取下一个事件。
        public mutating func next() async -> PipelineEvent? {
            await base.next()
        }
    }

    /// 创建异步迭代器。
    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(base: base.makeAsyncIterator(), lifetime: lifetime)
    }
}

/// 订阅句柄：先处理 `snapshot`，再接 `stream`，两者无缝衔接、不丢事件。
public struct EventSubscription: Sendable {
    /// 订阅建立时 EventBus 中保留的历史事件（可能因 `historyLimit` 上限而只含最近若干条）。
    public let snapshot: [PipelineEvent]
    /// 订阅之后发布的实时事件（单调 sequence 递增，自 snapshot 之后开始）。
    public let stream: EventStream

    /// 创建订阅句柄；通常由 `EventBus.subscribe()` 返回。
    public init(snapshot: [PipelineEvent], stream: AsyncStream<PipelineEvent>) {
        self.snapshot = snapshot
        self.stream = EventStream(stream)
    }

    /// 以内部生命周期创建订阅句柄。
    /// - Parameters:
    ///   - snapshot: 订阅建立时的历史事件。
    ///   - stream: 与生命周期绑定的实时事件流。
    init(snapshot: [PipelineEvent], stream: EventStream) {
        self.snapshot = snapshot
        self.stream = stream
    }
}

/// 事件总线（actor，Observer）。发布带单调递增 sequence 的 `PipelineEvent`，保存最近 `historyLimit` 条。
public actor EventBus: EventPublishing, EventSubscribing {
    /// 历史事件数组；`historyStart` 之前的元素是已淘汰但尚未压缩的头部。
    private var history: [PipelineEvent] = []
    /// 历史数组有效起始下标；达到阈值后整体压缩，使追加/淘汰均摊 O(1)。
    private var historyStart = 0
    private var nextSequence: Int = 1
    private var subscribers: [UUID: AsyncStream<PipelineEvent>.Continuation] = [:]
    private let historyLimit: Int
    /// 单个订阅者实时事件缓冲上限；超出后丢弃该订阅，避免慢消费者无限占用内存。
    private let subscriberBufferLimit: Int

    /// 创建事件总线。
    /// - Parameters:
    ///   - historyLimit: 历史环形缓冲保留的最大事件数；小于 1 时按 1 处理。
    ///   - subscriberBufferLimit: 单个订阅者实时事件缓冲上限；小于 1 时按 1 处理，超出后结束该订阅。
    public init(historyLimit: Int = 500, subscriberBufferLimit: Int = 1024) {
        self.historyLimit = max(1, historyLimit)
        self.subscriberBufferLimit = max(1, subscriberBufferLimit)
    }

    /// 发布事件：分配单调递增的 sequence、追加到历史（超出上限时淘汰最旧事件），并广播给所有订阅者。
    /// 订阅者缓冲满后丢弃该订阅，防止慢消费者无限积压内存。
    /// - Parameter payload: 要包装并广播的事件负载。
    public func publish(_ payload: PipelineEventPayload) async {
        let event = PipelineEvent(sequence: nextSequence, payload: payload)
        nextSequence += 1
        history.append(event)
        if history.count - historyStart > historyLimit {
            historyStart += 1
        }
        // 仅当废弃头部占比足够大时压缩，避免每次发布搬移整段历史。
        if historyStart >= 64, historyStart * 2 >= history.count {
            history.removeFirst(historyStart)
            historyStart = 0
        }
        var overflowed: [UUID] = []
        for (id, continuation) in subscribers {
            switch continuation.yield(event) {
            case .enqueued:
                break
            case .dropped, .terminated:
                overflowed.append(id)
            @unknown default:
                overflowed.append(id)
            }
        }
        for id in overflowed {
            subscribers.removeValue(forKey: id)?.finish()
        }
    }

    /// 当前保留的历史与下一 sequence。
    public func snapshot() -> (events: [PipelineEvent], nextSequence: Int) {
        (Array(history[historyStart...]), nextSequence)
    }

    /// 原子地取快照并注册实时流，避免快照与实时流之间漏事件。
    public func subscribe() -> EventSubscription {
        let id = UUID()
        let (stream, continuation) = AsyncStream<PipelineEvent>.makeStream(
            bufferingPolicy: .bufferingOldest(subscriberBufferLimit)
        )
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        let lifetime = SubscriptionLifetime(continuation: continuation)
        return EventSubscription(
            snapshot: Array(history[historyStart...]),
            stream: EventStream(base: stream, lifetime: lifetime)
        )
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    /// 当前活跃订阅数（供生命周期测试与诊断使用）。
    func activeSubscriptionCount() -> Int {
        subscribers.count
    }

    deinit {
        for continuation in subscribers.values {
            continuation.finish()
        }
    }
}
