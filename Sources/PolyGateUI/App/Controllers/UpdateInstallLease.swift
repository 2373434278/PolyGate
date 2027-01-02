import Foundation

/// 更新安装准入租约：持有期间运行时准入保持关闭，显式 `release()` 或最后一个持有者释放时自动归还。
///
/// 由安装闸门在返回 `.available` 时交给调用方；即使调用方丢弃结果，`deinit` 也会异步归还闸门，
/// 避免准入被永久关闭。
public final class UpdateInstallLease: @unchecked Sendable {
    /// 仅保护 `releaseHandler` 的一次性取出；所有公开操作与 `deinit` 线程安全。
    private let lock = NSLock()
    private var releaseHandler: (@Sendable () async -> Void)?
    private var releaseTask: Task<Void, Never>?

    /// 创建租约；`releaseHandler` 必须可在任意线程调用且自身幂等。
    public init(releaseHandler: @escaping @Sendable () async -> Void) {
        self.releaseHandler = releaseHandler
    }

    /// 归还租约；重复或并发调用都会等待同一次释放完成。
    public func release() async {
        await releaseTaskOnce()?.value
    }

    /// 丢弃租约时异步归还；释放仍在运行时不会阻塞析构。
    deinit {
        _ = releaseTaskOnce()
    }

    /// 在锁内取出释放回调并只创建一个释放任务；并发调用复用同一任务。
    private func releaseTaskOnce() -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        if let releaseTask { return releaseTask }
        guard let handler = releaseHandler else { return nil }
        releaseHandler = nil
        let task = Task { await handler() }
        releaseTask = task
        return task
    }
}
