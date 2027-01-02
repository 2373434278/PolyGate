import Darwin
import Dispatch
import Foundation
import os

/// 监听配置目录及其中的 `config.json` / `agents.json`。
///
/// 同时监听目录本身（原子替换、创建、删除）与文件节点（同 inode 原地写入）；
/// 目录被删除或替换后由父目录监听重新建立目录监听，目录重新出现后恢复监听。
public final class ConfigDirectoryWatcher: @unchecked Sendable {
    /// 打开监听描述符失败时的诊断日志器。
    private static let logger = Logger(subsystem: "dev.polygate.app", category: "config-watch")

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private struct FileWatch {
        let fd: Int32
        let source: DispatchSourceFileSystemObject
    }

    private static var eventMask: DispatchSource.FileSystemEvent {
        [.write, .extend, .rename, .delete, .attrib]
    }
    private static let watchedFileNames = ["config.json", "agents.json"]

    private let lock = NSLock()
    private let directory: URL
    private let parentDirectory: URL
    private let queue: DispatchQueue
    private let eventHandler: @Sendable () -> Void

    private var stopped = false
    private var directoryFD: Int32 = -1
    private var directorySource: DispatchSourceFileSystemObject?
    private var parentFD: Int32 = -1
    private var parentSource: DispatchSourceFileSystemObject?
    private var fileWatches: [String: FileWatch] = [:]

    /// 创建目录监听器；目录无法打开时抛出 `ConfigStoreError.io`。
    /// - Parameters:
    ///   - directory: 要监听的配置目录。
    ///   - queue: 事件处理队列，必须为串行队列（默认使用独立的串行队列）；事件处理器假定回调不会并发执行。
    ///   - eventHandler: 目录或配置文件发生变化时回调；可能被多次触发，调用方需自行防抖。
    /// - Throws: 目录无法打开时抛出 `ConfigStoreError.io`。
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
        self.directory = directory
        self.parentDirectory = directory.deletingLastPathComponent()
        self.queue = queue
        self.eventHandler = eventHandler
        self.directoryFD = fd

        let parentFD = open(parentDirectory.path, O_EVTONLY)
        self.parentFD = parentFD >= 0 ? parentFD : -1
        if parentFD < 0 {
            Self.logger.error(
                "无法监听父目录（\(self.parentDirectory.path, privacy: .private)）：\(String(cString: strerror(errno)), privacy: .public)"
            )
        }

        let directorySource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: Self.eventMask,
            queue: queue
        )
        directorySource.setEventHandler { [weak self] in
            self?.handleDirectoryEvent(firedFD: fd)
        }
        directorySource.setCancelHandler {
            close(fd)
        }
        self.directorySource = directorySource
        directorySource.resume()

        if parentFD >= 0 {
            let parentSource = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: parentFD,
                eventMask: Self.eventMask,
                queue: queue
            )
            parentSource.setEventHandler { [weak self] in
                self?.handleParentEvent(firedFD: parentFD)
            }
            parentSource.setCancelHandler {
                close(parentFD)
            }
            self.parentSource = parentSource
            parentSource.resume()
        }

        refreshFileWatches()
    }

    deinit {
        stop()
    }

    /// 停止监听；幂等，可在任意队列调用。停止后不再派发新的回调，但已在执行中的回调可能尚未返回。
    public func stop() {
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        stopped = true
        var sources: [DispatchSourceFileSystemObject] = []
        if let directorySource {
            sources.append(directorySource)
        }
        if let parentSource {
            sources.append(parentSource)
        }
        sources.append(contentsOf: fileWatches.values.map(\.source))
        directorySource = nil
        parentSource = nil
        directoryFD = -1
        parentFD = -1
        fileWatches = [:]
        lock.unlock()
        for source in sources {
            source.cancel()
        }
    }

    // MARK: - 事件处理

    private func handleDirectoryEvent(firedFD: Int32) {
        lock.lock()
        guard !stopped, directoryFD == firedFD else {
            lock.unlock()
            return
        }
        lock.unlock()
        refreshDirectorySource()
        refreshFileWatches()
        notifyIfActive()
    }

    private func handleParentEvent(firedFD: Int32) {
        lock.lock()
        guard !stopped, parentFD == firedFD else {
            lock.unlock()
            return
        }
        let currentFD = directoryFD
        let currentID = currentFD >= 0 ? Self.identity(ofFD: currentFD) : nil
        lock.unlock()

        let pathID = Self.identity(atPath: directory.path)
        let needsRearm: Bool
        if let currentID, let pathID {
            needsRearm = currentID != pathID
        } else {
            needsRearm = (currentID != nil) != (pathID != nil)
        }
        guard needsRearm else { return }
        refreshDirectorySource()
        refreshFileWatches()
        notifyIfActive()
    }

    private func handleFileEvent(firedFD: Int32, name: String) {
        lock.lock()
        guard !stopped, let watch = fileWatches[name], watch.fd == firedFD else {
            lock.unlock()
            return
        }
        lock.unlock()
        refreshFileWatch(named: name)
        notifyIfActive()
    }

    /// 仅在监听器尚未停止时派发事件，避免 `stop()` 完成后仍向调用方回调。
    private func notifyIfActive() {
        lock.lock()
        let active = !stopped
        lock.unlock()
        guard active else { return }
        eventHandler()
    }

    // MARK: - 监听器维护

    /// 目录路径不存在或 inode 变化时重开目录监听；失败后由父目录监听等待目录重新出现。
    private func refreshDirectorySource() {
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        let existingFD = directoryFD
        let existingID = existingFD >= 0 ? Self.identity(ofFD: existingFD) : nil
        let pathID = Self.identity(atPath: directory.path)
        if let existingID, let pathID, existingID == pathID {
            lock.unlock()
            return
        }
        let oldSource = directorySource
        directorySource = nil
        directoryFD = -1
        if pathID != nil {
            let fd = open(directory.path, O_EVTONLY)
            if fd >= 0 {
                let source = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd,
                    eventMask: Self.eventMask,
                    queue: queue
                )
                source.setEventHandler { [weak self] in
                    self?.handleDirectoryEvent(firedFD: fd)
                }
                source.setCancelHandler {
                    close(fd)
                }
                directorySource = source
                directoryFD = fd
                source.resume()
            } else {
                Self.logger.error(
                    "重新打开目录监听失败（\(self.directory.path, privacy: .private)）：\(String(cString: strerror(errno)), privacy: .public)"
                )
            }
        }
        lock.unlock()
        oldSource?.cancel()
    }

    private func refreshFileWatches() {
        for name in Self.watchedFileNames {
            refreshFileWatch(named: name)
        }
    }

    /// 文件缺失或 inode 变化时替换文件节点监听；同 inode 原地写入保留现有关联。
    private func refreshFileWatch(named name: String) {
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        let existing = fileWatches[name]
        let path = directory.appendingPathComponent(name)
        let pathID = Self.identity(atPath: path.path)
        let existingID = existing.flatMap { Self.identity(ofFD: $0.fd) }
        if let existingID, let pathID, existingID == pathID {
            lock.unlock()
            return
        }
        if existing != nil {
            fileWatches[name] = nil
        }
        if pathID != nil {
            let fd = open(path.path, O_EVTONLY)
            if fd >= 0 {
                let source = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd,
                    eventMask: Self.eventMask,
                    queue: queue
                )
                source.setEventHandler { [weak self] in
                    self?.handleFileEvent(firedFD: fd, name: name)
                }
                source.setCancelHandler {
                    close(fd)
                }
                fileWatches[name] = FileWatch(fd: fd, source: source)
                source.resume()
            } else {
                Self.logger.error(
                    "打开文件监听失败（\(path.path, privacy: .private)）：\(String(cString: strerror(errno)), privacy: .public)"
                )
            }
        }
        lock.unlock()
        existing?.source.cancel()
    }

    // MARK: - 文件标识

    private static func identity(ofFD fd: Int32) -> FileIdentity? {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        return FileIdentity(device: info.st_dev, inode: info.st_ino)
    }

    private static func identity(atPath path: String) -> FileIdentity? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileIdentity(device: info.st_dev, inode: info.st_ino)
    }
}
