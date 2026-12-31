import Foundation

/// 更新安装准入租约：持有期间运行时准入保持关闭，显式 `release()` 或最后一个持有者释放时自动归还。
///
/// 由安装闸门在返回 `.available` 时交给调用方；即使调用方丢弃结果，`deinit` 也会异步归还闸门，
/// 避免准入被永久关闭。
public final class UpdateInstallLease: @unchecked Sendable {
    /// 仅保护 `releaseHandler` 的一次性取出；所有公开操作与 `deinit` 线程安全。
    private let lock = NSLock()
    private var releaseHandler: (@Sendable () async -> Void)?

    /// 创建租约；`releaseHandler` 必须可在任意线程调用且自身幂等。
    public init(releaseHandler: @escaping @Sendable () async -> Void) {
        self.releaseHandler = releaseHandler
    }

    /// 归还租约；重复调用无效果。
    public func release() async {
        if let handler = takeReleaseHandler() {
            await handler()
        }
    }

    deinit {
        if let handler = takeReleaseHandler() {
            Task { await handler() }
        }
    }

    /// 在同步上下文取出并清空释放回调，保证只执行一次。
    private func takeReleaseHandler() -> (@Sendable () async -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        let handler = releaseHandler
        releaseHandler = nil
        return handler
    }
}
