import Foundation

/// 等待共享非结构化任务完成，同时让等待者自身的取消立即生效；不会取消共享任务。
///
/// 共享任务仍由创建者拥有并在完成后释放；等待者的取消只唤醒本等待者。
/// 内部状态由 `lock` 保护，续体恢复只执行一次。
final class CancellableSharedTaskWaiter<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var observer: Task<Void, Never>?
    private var isFinished = false
    private var isCancelled = false

    /// 等待共享任务结果；调用任务取消时立即抛出 `CancellationError`。
    func wait(for task: Task<Value, Error>) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                startWaiting(task: task, continuation: continuation)
            }
        } onCancel: {
            cancelWaiting()
        }
    }

    /// 登记等待者并为共享任务创建弱引用观察者。
    private func startWaiting(
        task: Task<Value, Error>,
        continuation: CheckedContinuation<Value, Error>
    ) {
        lock.lock()
        if isCancelled || Task.isCancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        observer = Task { [weak self] in
            let result: Result<Value, Error>
            do {
                result = .success(try await task.value)
            } catch {
                result = .failure(error)
            }
            self?.finish(result)
        }
        lock.unlock()
    }

    /// 在共享任务完成后恢复等待者（若尚未取消）。
    private func finish(_ result: Result<Value, Error>) {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        isFinished = true
        let continuation = continuation
        self.continuation = nil
        observer = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    /// 取消等待者并恢复取消错误；共享任务继续运行。
    private func cancelWaiting() {
        lock.lock()
        isCancelled = true
        guard !isFinished, let continuation else {
            lock.unlock()
            return
        }
        isFinished = true
        self.continuation = nil
        observer = nil
        lock.unlock()
        continuation.resume(throwing: CancellationError())
    }
}
