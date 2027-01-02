import Foundation

/// 串行化共享插件依赖缓存上的 `bun add` 与重试清理。
///
/// 所有可变状态由 `lock` 保护；`lock` 只在入队和唤醒时短暂持有，
/// 不跨 `await` 持有。取消等待中的调用会立即抛出 `CancellationError`。
/// 所有共享同一缓存目录的物化器必须注入同一实例以保持互斥。
public final class CancellableAsyncMutex: @unchecked Sendable {
    /// 一次成功获取所得的持有凭证；释放时必须归还对应凭证，防止误释放或重复释放。
    public struct Lease: Sendable, Equatable {
        /// 持有者唯一标识。
        fileprivate let id: UUID
    }

    private let lock = NSLock()
    private var isLocked = false
    private var owner: UUID?
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Lease, Error>)] = []

    /// 创建互斥量。
    public init() {}

    /// 获取互斥量并返回持有凭证；若当前任务在等待期间被取消则抛出 `CancellationError`。
    public func acquire() async throws -> Lease {
        let id = UUID()
        let lease = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Lease, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !isLocked {
                    isLocked = true
                    owner = id
                    lock.unlock()
                    continuation.resume(returning: Lease(id: id))
                    return
                }
                waiters.append((id: id, continuation: continuation))
                lock.unlock()
            }
        } onCancel: {
            cancelWaiter(id)
        }
        if Task.isCancelled {
            release(lease)
            throw CancellationError()
        }
        return lease
    }

    /// 释放调用方持有的凭证并唤醒最早的等待者；所有权不符或重复释放立即失败关闭。
    public func release(_ lease: Lease) {
        lock.lock()
        guard isLocked, owner == lease.id else {
            lock.unlock()
            preconditionFailure("CancellableAsyncMutex.release 使用了无效或已释放的租约")
        }
        guard !waiters.isEmpty else {
            isLocked = false
            owner = nil
            lock.unlock()
            return
        }
        let next = waiters.removeFirst()
        owner = next.id
        lock.unlock()
        next.continuation.resume(returning: Lease(id: next.id))
    }

    /// 取消指定等待者；尚未入队时无需登记，后续入队检查会直接看到取消状态。
    private func cancelWaiter(_ id: UUID) {
        lock.lock()
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            lock.unlock()
            waiter.continuation.resume(throwing: CancellationError())
            return
        }
        lock.unlock()
    }
}
