import Darwin
import Dispatch
import Foundation

/// 监听配置目录的文件系统变化（写入、扩展、改名、删除、属性变更）；事件在指定队列回调。
public final class ConfigDirectoryWatcher: @unchecked Sendable {
    private let lock = NSLock()
    private var source: DispatchSourceFileSystemObject?

    /// 创建目录监听器并立即开始监听；事件到达时在 `queue` 上调用 `eventHandler`。
    /// - Parameters:
    ///   - directory: 要监听的目录路径。
    ///   - queue: 接收文件系统事件的调度队列。
    ///   - eventHandler: 目录发生变化时调用的处理器。
    /// - Throws: 目录无法打开监听时抛出 `ConfigStoreError.io`。
    public init(
        directory: URL,
        queue: DispatchQueue = DispatchQueue(label: "com.polygate.config-watch"),
        eventHandler: @escaping @Sendable () -> Void
    ) throws {
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else {
            throw ConfigStoreError.io(
                file: "数据目录",
                reason: "无法监听变更：\(String(cString: strerror(errno)))"
            )
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete, .attrib],
            queue: queue
        )
        source.setEventHandler(handler: eventHandler)
        source.setCancelHandler {
            close(fd)
        }
        self.source = source
        source.resume()
    }

    /// 停止监听并释放文件描述符；可重复调用。
    public func stop() {
        lock.lock()
        let source = self.source
        self.source = nil
        lock.unlock()
        source?.cancel()
    }

    deinit {
        stop()
    }
}
