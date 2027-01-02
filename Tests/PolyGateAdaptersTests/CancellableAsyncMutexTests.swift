import XCTest
import PolyGateAdapters

/// `CancellableAsyncMutex` 的取消、交接与 FIFO 契约测试。
@MainActor
final class CancellableAsyncMutexTests: XCTestCase {
    private actor Recorder {
        private(set) var entries: [String] = []
        func record(_ entry: String) {
            entries.append(entry)
        }
    }

    private func pause() async {
        try? await Task.sleep(for: .milliseconds(60))
    }

    /// 已取消任务调用 acquire 必须立即抛 CancellationError 且不占用锁。
    func testAcquireThrowsWhenTaskAlreadyCancelled() async throws {
        let mutex = CancellableAsyncMutex()
        let task = Task<Void, Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            try await mutex.acquire()
        }
        do {
            try await task.value
            XCTFail("已取消任务不应成功获得锁")
        } catch is CancellationError {
            // 预期取消。
        }
        let lease = try await mutex.acquire()
        mutex.release(lease)
    }

    /// 等待期间取消必须及时抛出，且锁仍可被后续调用获得。
    func testAcquireThrowsWhenCancelledWhileWaiting() async throws {
        let mutex = CancellableAsyncMutex()
        let held = try await mutex.acquire()
        let waiter = Task<Void, Error> {
            let lease = try await mutex.acquire()
            mutex.release(lease)
        }
        await pause()
        waiter.cancel()
        do {
            try await waiter.value
            XCTFail("等待中的任务取消后不应获得锁")
        } catch is CancellationError {
            // 预期取消。
        }
        mutex.release(held)
        let lease = try await mutex.acquire()
        mutex.release(lease)
    }

    /// 取消等待中的任务后，其余等待者保持 FIFO 顺序。
    func testCancelledWaiterRemovalPreservesFIFOOrder() async throws {
        let mutex = CancellableAsyncMutex()
        let recorder = Recorder()
        let held = try await mutex.acquire()
        let first = Task<Void, Error> {
            let lease = try await mutex.acquire()
            await recorder.record("first")
            mutex.release(lease)
        }
        await pause()
        let second = Task<Void, Error> {
            let lease = try await mutex.acquire()
            await recorder.record("second")
            mutex.release(lease)
        }
        await pause()
        first.cancel()
        do {
            try await first.value
            XCTFail("已取消的等待者不应获得锁")
        } catch is CancellationError {
            // 预期取消。
        }
        mutex.release(held)
        try await second.value
        let entries = await recorder.entries
        XCTAssertEqual(entries, ["second"])
        let lease = try await mutex.acquire()
        mutex.release(lease)
    }

    /// 锁交接给已取消的等待者时，post-await 检查必须归还锁并抛出取消。
    func testAcquireReleasesLockWhenCancelledDuringHandoff() async throws {
        let mutex = CancellableAsyncMutex()
        let recorder = Recorder()
        let held = try await mutex.acquire()
        let waiter = Task<Void, Error> {
            let lease = try await mutex.acquire()
            await recorder.record("acquired")
            mutex.release(lease)
        }
        await pause()
        // release 唤醒 continuation 后、等待任务恢复执行前取消；主 actor 保证顺序。
        mutex.release(held)
        waiter.cancel()
        do {
            try await waiter.value
            XCTFail("交接期间取消不应成功获得锁")
        } catch is CancellationError {
            // 预期取消。
        }
        let entries = await recorder.entries
        XCTAssertEqual(entries, [])
        let lease = try await mutex.acquire()
        mutex.release(lease)
    }
}
